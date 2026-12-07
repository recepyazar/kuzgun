// Abstract model of the Kuzgun coherence protocol (multicore design, v1):
// MESI L1s, an inclusive L2 with a precise directory, TileLink-C-like
// channels A (acquire / get), B (probe), C (probe ack / release), D (grant /
// access ack / release ack), E (grant ack); one active transaction per line
// at the L2.  One cache line, DW-bit data, N cores (proved with N = 2 and 3).
// Each cycle every core may start a load, a store (value chosen by the
// solver), an eviction, an LR or an SC, and its I$ may read the line (Get);
// the L2 may evict the line (back-invalidating every L1 copy).
// Properties: single writer / multiple readers; data value (every valid copy,
// the L2 copy and memory hold the last stored value; an I$ read returns it);
// inclusion (no L1 copy without the L2 line); LR / SC atomicity (an SC only
// succeeds if nobody wrote since its LR); bounded completion of every request.
module coh_model #(
  parameter int N  = 2,
  parameter int DW = 2,
  parameter int LIM = 40           // bound on cycles a request may wait
) (
  input logic              clk,
  input logic [1:0]        op   [N],   // 0 none, 1 load, 2 store, 3 evict
  input logic [1:0]        atom [N],   // 0 none, 1 LR, 2 SC (takes precedence over op)
  input logic              fetch [N],  // the core's I$ reads the line
  input logic [DW-1:0]     sval [N],   // value of a store / SC
  input logic              l2_ev       // the L2 wants to evict the line
);
  localparam int NW = (N > 1) ? $clog2(N) : 1;

  // ---------------------------------------------------------------- reset
  logic rst = 1'b1;
  always_ff @(posedge clk) rst <= 1'b0;

  // ---------------------------------------------------------------- encodings
  typedef enum logic [2:0] { I, S, E, M, IS_D, IM_D, SM_D, XI_A } l1s_e;
  typedef enum logic [2:0] { NTOB, NTOT, BTOT, GET, EVICT } acq_e;   // EVICT: L2-internal
  typedef enum logic [1:0] { PACK, PACKD, REL, RELD } c_e;
  typedef enum logic [2:0] { GDB, GDT, GT, RACK, AAD } d_e;

  // ---------------------------------------------------------------- state
  l1s_e              st   [N];
  logic [DW-1:0]     dat  [N];
  logic              pend_st [N];       // a store waits for T permission
  logic [DW-1:0]     pend_v  [N];
  logic              pend_lr [N];       // an LR waits for T permission
  logic              resv [N];          // LR reservation
  logic              wsl  [N];          // ghost: somebody wrote since this core's LR
  logic              ic_p [N];          // I$ Get outstanding
  // channels (one entry each)
  logic a_v [N];  acq_e a_k [N];
  logic b_v [N];  logic b_toN [N];
  logic c_v [N];  c_e   c_k [N];  logic [DW-1:0] c_d [N];
  logic d_v [N];  d_e   d_k [N];  logic [DW-1:0] d_d [N];
  logic e_v [N];
  // L2
  logic          l2_v;                 // the L2 holds the line
  logic [N-1:0]  sharers;
  logic          own_v;
  logic [NW-1:0] own;
  logic [DW-1:0] l2d;
  logic [DW-1:0] mem;                  // DRAM copy
  logic          busy, granted;
  logic [NW-1:0] rq;
  acq_e          rq_k;
  logic [N-1:0]  probes;               // probe acks still expected
  logic [NW-1:0] rr;                   // round-robin pointer for A
  // ghost / checks
  logic [DW-1:0] last;                 // value of the last store
  logic          get_err, sc_err;
  logic [1:0]    sc_ev [N];            // ghost: SC this cycle (1 succeeded, 2 failed)
  int            wait_c [N], wait_ic [N];

  // ---------------------------------------------------------------- next state
  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < N; i++) begin
        st[i] <= I; dat[i] <= '0; pend_st[i] <= 1'b0; pend_v[i] <= '0; pend_lr[i] <= 1'b0;
        resv[i] <= 1'b0; wsl[i] <= 1'b0; ic_p[i] <= 1'b0;
        a_v[i] <= 1'b0; b_v[i] <= 1'b0; c_v[i] <= 1'b0; d_v[i] <= 1'b0; e_v[i] <= 1'b0;
        a_k[i] <= NTOB; b_toN[i] <= 1'b0; c_k[i] <= PACK; c_d[i] <= '0; d_k[i] <= GDB; d_d[i] <= '0;
        wait_c[i] <= 0; wait_ic[i] <= 0;
      end
      l2_v <= 1'b0; sharers <= '0; own_v <= 1'b0; own <= '0; l2d <= '0; mem <= '0;
      busy <= 1'b0; granted <= 1'b0; rq <= '0; rq_k <= NTOB; probes <= '0; rr <= '0;
      last <= '0; get_err <= 1'b0; sc_err <= 1'b0;
      for (int i = 0; i < N; i++) sc_ev[i] <= 2'd0;
    end else begin
      // working copies (blocking), written back at the end
      l1s_e st_n [N]; logic [DW-1:0] dat_n [N]; logic pst_n [N]; logic [DW-1:0] pv_n [N];
      logic plr_n [N]; logic resv_n [N]; logic wsl_n [N]; logic icp_n [N];
      logic a_vn [N]; acq_e a_kn [N]; logic b_vn [N]; logic b_tn [N];
      logic c_vn [N]; c_e c_kn [N]; logic [DW-1:0] c_dn [N];
      logic d_vn [N]; d_e d_kn [N]; logic [DW-1:0] d_dn [N]; logic e_vn [N];
      logic l2v_n; logic [N-1:0] sh_n; logic ov_n; logic [NW-1:0] ow_n; logic [DW-1:0] l2_n, mem_n;
      logic busy_n, gr_n; logic [NW-1:0] rq_n, rr_n; acq_e rqk_n; logic [N-1:0] pr_n;
      logic [DW-1:0] last_n; logic gerr_n, serr_n; logic [1:0] scev_n [N];
      logic fin [N], fin_ic [N];             // a D$ / I$ request of core i completed this cycle
      logic wrote; int wr_core;              // a write happened this cycle (by wr_core)
      st_n = st; dat_n = dat; pst_n = pend_st; pv_n = pend_v; plr_n = pend_lr;
      resv_n = resv; wsl_n = wsl; icp_n = ic_p;
      a_vn = a_v; a_kn = a_k; b_vn = b_v; b_tn = b_toN; c_vn = c_v; c_kn = c_k; c_dn = c_d;
      d_vn = d_v; d_kn = d_k; d_dn = d_d; e_vn = e_v;
      l2v_n = l2_v; sh_n = sharers; ov_n = own_v; ow_n = own; l2_n = l2d; mem_n = mem;
      busy_n = busy; gr_n = granted; rq_n = rq; rqk_n = rq_k; pr_n = probes; rr_n = rr;
      last_n = last; gerr_n = get_err; serr_n = sc_err;
      for (int i = 0; i < N; i++) scev_n[i] = 2'd0;

      // ======================= L2 =======================
      // C channel first (TileLink: C never waits for A)
      for (int i = 0; i < N; i++) if (c_vn[i] && !d_vn[i]) begin
        unique case (c_kn[i])
          REL, RELD: begin                       // voluntary release
            if (c_kn[i] == RELD) l2_n = c_dn[i];
            sh_n[i] = 1'b0;
            if (ov_n && ow_n == NW'(i)) ov_n = 1'b0;
            d_vn[i] = 1'b1; d_kn[i] = RACK;
            c_vn[i] = 1'b0;
          end
          PACK, PACKD: begin                     // probe ack
            if (c_kn[i] == PACKD) l2_n = c_dn[i];
            pr_n[i] = 1'b0;
            if (rqk_n == NTOB || rqk_n == GET) begin   // probe toB: owner -> sharer
              if (ov_n && ow_n == NW'(i)) begin ov_n = 1'b0; sh_n[i] = 1'b1; end
            end else begin                       // probe toN
              sh_n[i] = 1'b0;
              if (ov_n && ow_n == NW'(i)) ov_n = 1'b0;
            end
            c_vn[i] = 1'b0;
          end
        endcase
      end
      // finish the transaction when all probe acks are in
      if (busy_n && !gr_n && pr_n == '0) begin
        unique case (rqk_n)
          EVICT: begin                           // every copy is gone: write back, drop the line
            mem_n = l2_n; l2v_n = 1'b0; busy_n = 1'b0;
          end
          GET: if (!d_vn[rq_n]) begin            // I$ read: current data, no state, no ack
            d_vn[rq_n] = 1'b1; d_kn[rq_n] = AAD; d_dn[rq_n] = l2_n;
            if (l2_n != last_n) gerr_n = 1'b1;
            busy_n = 1'b0;
          end
          default: if (!d_vn[rq_n]) begin
            unique case (rqk_n)
              NTOB: begin
                if (!ov_n && (sh_n & ~(N'(1) << rq_n)) == '0) begin   // nobody else: E
                  d_kn[rq_n] = GDT; ov_n = 1'b1; ow_n = rq_n; sh_n[rq_n] = 1'b0;
                end else begin
                  d_kn[rq_n] = GDB; sh_n[rq_n] = 1'b1;
                end
              end
              NTOT: begin d_kn[rq_n] = GDT; ov_n = 1'b1; ow_n = rq_n; sh_n = '0; end
              default: begin                     // BTOT
                d_kn[rq_n] = sh_n[rq_n] ? GT : GDT;   // lost its copy meanwhile: data needed
                ov_n = 1'b1; ow_n = rq_n; sh_n = '0;
              end
            endcase
            d_vn[rq_n] = 1'b1; d_dn[rq_n] = l2_n; gr_n = 1'b1;
          end
        endcase
      end
      // grant ack closes an acquire
      if (busy_n && gr_n && e_vn[rq_n]) begin e_vn[rq_n] = 1'b0; busy_n = 1'b0; gr_n = 1'b0; end
      // accept a new request (round robin), refill a missing line, send probes
      if (!busy_n) begin
        for (int k = 0; k < N; k++) begin
          int i;
          i = (int'(rr_n) + k) % N;
          if (!busy_n && a_vn[i]) begin
            logic [N-1:0] pm;
            busy_n = 1'b1; gr_n = 1'b0; rq_n = NW'(i); rqk_n = a_kn[i]; a_vn[i] = 1'b0;
            if (!l2v_n) begin l2v_n = 1'b1; l2_n = mem_n; end
            pm = '0;
            if (a_kn[i] == GET) begin
              if (ov_n) pm[ow_n] = 1'b1;          // also the requester's own D$
            end else if (a_kn[i] == NTOB) begin
              if (ov_n && ow_n != NW'(i)) pm[ow_n] = 1'b1;
            end else begin
              pm = sh_n & ~(N'(1) << i);
              if (ov_n && ow_n != NW'(i)) pm[ow_n] = 1'b1;
            end
            for (int j = 0; j < N; j++) if (pm[j]) begin
              b_vn[j] = 1'b1; b_tn[j] = !(a_kn[i] == NTOB || a_kn[i] == GET);
            end
            pr_n = pm;
            rr_n = NW'((i + 1) % N);
          end
        end
      end
      // L2 eviction of the line (back-invalidation), when idle
      if (!busy_n && l2v_n && l2_ev) begin
        logic [N-1:0] pm;
        pm = sh_n;
        if (ov_n) pm[ow_n] = 1'b1;
        busy_n = 1'b1; gr_n = 1'b0; rqk_n = EVICT;
        for (int j = 0; j < N; j++) if (pm[j]) begin b_vn[j] = 1'b1; b_tn[j] = 1'b1; end
        pr_n = pm;
      end

      // ======================= L1s =======================
      wrote = 1'b0; wr_core = 0;
      for (int i = 0; i < N; i++) begin
        fin[i] = 1'b0; fin_ic[i] = 1'b0;
        // D: grants, release acks, I$ data
        if (d_vn[i] && !e_vn[i]) begin
          unique case (d_kn[i])
            GDB:  begin st_n[i] = S; dat_n[i] = d_dn[i]; e_vn[i] = 1'b1; fin[i] = 1'b1; end
            GDT:  begin st_n[i] = (st_n[i] == IS_D) ? E : M; dat_n[i] = d_dn[i]; e_vn[i] = 1'b1; fin[i] = 1'b1; end
            GT:   begin st_n[i] = M; e_vn[i] = 1'b1; fin[i] = 1'b1; end
            RACK: begin st_n[i] = I; fin[i] = 1'b1; end
            AAD:  begin icp_n[i] = 1'b0; fin_ic[i] = 1'b1; end
          endcase
          d_vn[i] = 1'b0;
          if (fin[i] && st_n[i] == M && pst_n[i]) begin    // the waiting store completes
            dat_n[i] = pv_n[i]; last_n = pv_n[i]; pst_n[i] = 1'b0;
            wrote = 1'b1; wr_core = i;
          end
          if (fin[i] && st_n[i] inside {E, M} && plr_n[i]) begin   // the waiting LR completes
            resv_n[i] = 1'b1; wsl_n[i] = 1'b0; plr_n[i] = 1'b0;
          end
        end
        // B: probes (answered in every state, also while waiting)
        if (b_vn[i] && !c_vn[i]) begin
          c_vn[i] = 1'b1; c_kn[i] = PACK; c_dn[i] = dat_n[i];
          unique case (st_n[i])
            M:    begin c_kn[i] = PACKD; st_n[i] = b_tn[i] ? I : S; end
            E:    st_n[i] = b_tn[i] ? I : S;
            S:    if (b_tn[i]) st_n[i] = I;
            SM_D: if (b_tn[i]) st_n[i] = IM_D;   // lost the copy: the grant will carry data
            default: ;                           // I, IS_D, IM_D, XI_A: no copy
          endcase
          resv_n[i] = 1'b0;                      // losing write permission ends the reservation
          b_vn[i] = 1'b0;
        end
        // core: a new D$ operation in a stable state
        if (!a_vn[i] && !c_vn[i] && !pst_n[i] && !plr_n[i]) begin
          if (atom[i] == 2'd1) begin             // LR: needs T
            unique case (st_n[i])
              E, M: begin resv_n[i] = 1'b1; wsl_n[i] = 1'b0; end
              S:    begin a_vn[i] = 1'b1; a_kn[i] = BTOT; st_n[i] = SM_D; plr_n[i] = 1'b1; end
              I:    begin a_vn[i] = 1'b1; a_kn[i] = NTOT; st_n[i] = IM_D; plr_n[i] = 1'b1; end
              default: ;
            endcase
          end else if (atom[i] == 2'd2) begin    // SC
            if (resv_n[i] && st_n[i] inside {E, M}) begin
              if (wsl_n[i]) serr_n = 1'b1;
              st_n[i] = M; dat_n[i] = sval[i]; last_n = sval[i];
              wrote = 1'b1; wr_core = i; scev_n[i] = 2'd1;
            end else scev_n[i] = 2'd2;
            resv_n[i] = 1'b0;
          end else begin
            unique case (op[i])
              2'd1: if (st_n[i] == I) begin a_vn[i] = 1'b1; a_kn[i] = NTOB; st_n[i] = IS_D; end
              2'd2: unique case (st_n[i])
                      E, M: begin st_n[i] = M; dat_n[i] = sval[i]; last_n = sval[i]; wrote = 1'b1; wr_core = i; end
                      S:    begin a_vn[i] = 1'b1; a_kn[i] = BTOT; st_n[i] = SM_D; pst_n[i] = 1'b1; pv_n[i] = sval[i]; end
                      I:    begin a_vn[i] = 1'b1; a_kn[i] = NTOT; st_n[i] = IM_D; pst_n[i] = 1'b1; pv_n[i] = sval[i]; end
                      default: ;
                    endcase
              2'd3: begin
                      unique case (st_n[i])
                        S, E: begin c_vn[i] = 1'b1; c_kn[i] = REL;  st_n[i] = XI_A; end
                        M:    begin c_vn[i] = 1'b1; c_kn[i] = RELD; c_dn[i] = dat_n[i]; st_n[i] = XI_A; end
                        default: ;
                      endcase
                      resv_n[i] = 1'b0;
                    end
              default: ;
            endcase
          end
        end
        // I$ read (needs the A channel)
        if (fetch[i] && !a_vn[i] && !icp_n[i]) begin a_vn[i] = 1'b1; a_kn[i] = GET; icp_n[i] = 1'b1; end
      end
      // a write ends every reservation's guarantee ("somebody wrote"), and the
      // writer's own reservation
      if (wrote) begin
        for (int j = 0; j < N; j++) wsl_n[j] = 1'b1;
        resv_n[wr_core] = 1'b0;
      end

      // cycles the current request has been waiting (restarts when a request
      // completes, also if the core starts the next one in the same cycle)
      for (int i = 0; i < N; i++) begin
        wait_c[i]  <= (fin[i] || !(st[i] inside {IS_D, IM_D, SM_D, XI_A})) ? 0 : wait_c[i] + 1;
        wait_ic[i] <= (fin_ic[i] || !ic_p[i]) ? 0 : wait_ic[i] + 1;
      end
      st <= st_n; dat <= dat_n; pend_st <= pst_n; pend_v <= pv_n; pend_lr <= plr_n;
      resv <= resv_n; wsl <= wsl_n; ic_p <= icp_n;
      a_v <= a_vn; a_k <= a_kn; b_v <= b_vn; b_toN <= b_tn; c_v <= c_vn; c_k <= c_kn; c_d <= c_dn;
      d_v <= d_vn; d_k <= d_kn; d_d <= d_dn; e_v <= e_vn;
      l2_v <= l2v_n; sharers <= sh_n; own_v <= ov_n; own <= ow_n; l2d <= l2_n; mem <= mem_n;
      busy <= busy_n; granted <= gr_n; rq <= rq_n; rq_k <= rqk_n; probes <= pr_n; rr <= rr_n;
      last <= last_n; get_err <= gerr_n; sc_err <= serr_n; sc_ev <= scev_n;
    end
  end

  // ---------------------------------------------------------------- properties
  always_comb if (!rst) begin
    int nw, nr, nc;
    nw = 0; nr = 0; nc = 0;
    for (int i = 0; i < N; i++) begin
      if (st[i] inside {E, M}) nw++;
      if (st[i] inside {S, SM_D}) nr++;
    end
    // single writer / multiple readers
    assert (nw <= 1);
    assert (nw == 0 || nr == 0);
    // data value: every valid copy holds the last stored value
    for (int i = 0; i < N; i++)
      if (st[i] inside {S, E, M, SM_D}) assert (dat[i] == last);
    // the L2 copy is current unless an L1 owns the line; memory is current
    // when the L2 does not hold the line
    if (l2_v && !own_v) assert (l2d == last);
    if (!l2_v) assert (mem == last);
    // inclusion: no L1 copy without the L2 line
    if (!l2_v) for (int i = 0; i < N; i++) assert (!(st[i] inside {S, E, M, SM_D}));
    // an I$ read returns the last stored value; an SC succeeds only without
    // an intervening write
    assert (!get_err);
    assert (!sc_err);
    // no request waits forever
    for (int i = 0; i < N; i++) begin
      assert (wait_c[i] < LIM);
      assert (wait_ic[i] < LIM);
    end
  end

  // reachability
  l1s_e st_q [N];
  logic busy_q; acq_e rqk_q; logic resv_q [N];
  always_ff @(posedge clk)          // reset too: the covers must not start from arbitrary values
    if (rst) begin
      for (int i = 0; i < N; i++) begin st_q[i] <= I; resv_q[i] <= 1'b0; end
      busy_q <= 1'b0; rqk_q <= NTOB;
    end else begin st_q <= st; busy_q <= busy; rqk_q <= rq_k; resv_q <= resv; end
  // ghost for the cover: core i's reservation ended without an SC (a probe
  // took write permission, or an eviction) and no SC or new LR since
  logic lost [N];
  always_ff @(posedge clk)
    for (int i = 0; i < N; i++)
      if (rst || resv[i] || sc_ev[i] != 2'd0) lost[i] <= 1'b0;
      else if (resv_q[i]) lost[i] <= 1'b1;
  always_comb if (!rst) begin
    cover (st[0] == M && st[1] == I);
    cover (st[0] == S && st[1] == S);
    cover (st_q[0] == SM_D && st[0] == IM_D);              // upgrade race
    cover (busy_q && rqk_q == EVICT && !busy && !l2_v);     // L2 eviction completed
    cover (rq_k == GET && busy && probes != '0);            // I$ read probing an owner
    cover (sc_ev[0] == 2'd1);                               // an SC succeeded
    cover (sc_ev[0] == 2'd2 && lost[0]);                    // an SC failed: its reservation was lost
  end
  // with 3+ cores: a write / upgrade probing two sharers at once
  if (N >= 3) begin : g_cov3
    always_comb if (!rst) begin
      int np;
      np = 0;
      for (int i = 0; i < N; i++) if (probes[i]) np++;
      cover (busy && rq_k inside {NTOT, BTOT} && np >= 2);
    end
  end
endmodule
