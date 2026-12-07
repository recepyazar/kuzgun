// Abstract model of the Kuzgun coherence protocol with TWO cache lines
// (multicore design, v2).  Same protocol as coh_model.sv (MESI L1s, inclusive
// L2 with a precise directory, TileLink-C-like channels A..E, L2 eviction,
// I$ Get, LR/SC), but every line has its own L1 states, data, directory, L2
// copy, memory copy and ghost "last value", and the L2 keeps one active
// transaction PER LINE: transactions on different lines run in parallel.
// The channels are shared between the lines: each core has one slot per
// channel and every message carries its line address.
// With STALL > 0 an L1 may stall (not take its B and D slots) for up to
// STALL cycles in a row, so messages of one line sit in a shared slot while
// the other line's traffic needs it.  Default STALL = 0: without back-pressure
// an L1 takes a B / D message in the cycle it arrives (as in coh_model.sv);
// with STALL = 2 bmc gets ~10x slower and PDR did not converge in 3.5 h.
// Each cycle every core may start one D$ operation (load, store, eviction,
// LR or SC) on a line chosen by the solver, and its I$ may read a line (Get);
// the L2 may evict either line.  The LR reservation holds one line address.
// Properties per line: single writer / multiple readers; data value (every
// valid copy, the L2 copy and memory hold that line's last stored value; an
// I$ read returns it); inclusion; LR / SC atomicity; bounded completion of
// every request on every line (also while the other line is busy).
module coh_model2 #(
  parameter int N   = 2,
  parameter int DW  = 2,
  parameter int LIM = 60,          // bound on cycles a request may wait
  parameter int STALL = 0          // an L1 stalls its B / D slots at most this many cycles in a row
) (
  input logic              clk,
  input logic [1:0]        op   [N],   // 0 none, 1 load, 2 store, 3 evict
  input logic [1:0]        atom [N],   // 0 none, 1 LR, 2 SC (takes precedence over op)
  input logic              ol   [N],   // line of the D$ operation
  input logic              fetch [N],  // the core's I$ reads a line ...
  input logic              fl   [N],   // ... this one
  input logic [DW-1:0]     sval [N],   // value of a store / SC
  input logic              l2_ev [2],  // the L2 wants to evict line l
  input logic              stall [N]   // the L1 does not take its B / D slots this cycle
);
  localparam int L  = 2;
  localparam int NW = (N > 1) ? $clog2(N) : 1;
  localparam int CW = 8;               // wait counter width (saturating)

  // ---------------------------------------------------------------- reset
  logic rst = 1'b1;
  always_ff @(posedge clk) rst <= 1'b0;

  // ---------------------------------------------------------------- encodings
  typedef enum logic [2:0] { I, S, E, M, IS_D, IM_D, SM_D, XI_A } l1s_e;
  typedef enum logic [2:0] { NTOB, NTOT, BTOT, GET, EVICT } acq_e;   // EVICT: L2-internal
  typedef enum logic [1:0] { PACK, PACKD, REL, RELD } c_e;
  typedef enum logic [2:0] { GDB, GDT, GT, RACK, AAD } d_e;

  // ---------------------------------------------------------------- state
  // L1s, per line
  l1s_e              st      [L][N];
  logic [DW-1:0]     dat     [L][N];
  logic              pend_st [L][N];    // a store waits for T permission
  logic [DW-1:0]     pend_v  [L][N];
  logic              pend_lr [L][N];    // an LR waits for T permission
  // per core
  logic              resv   [N];        // LR reservation ...
  logic              resv_l [N];        // ... on this line
  logic              wsl    [N];        // ghost: somebody wrote the reserved line since the LR
  logic              ic_p   [N];        // I$ Get outstanding ...
  logic              ic_l   [N];        // ... for this line
  // channels (one slot each per core, shared by the lines; *_l = line)
  logic a_v [N];  acq_e a_k [N];  logic a_l [N];
  logic b_v [N];  logic b_toN [N]; logic b_l [N];
  logic c_v [N];  c_e   c_k [N];  logic [DW-1:0] c_d [N];  logic c_l [N];
  logic d_v [N];  d_e   d_k [N];  logic [DW-1:0] d_d [N];  logic d_l [N];
  logic e_v [N];  logic e_l [N];
  // L2, per line
  logic          l2_v    [L];          // the L2 holds the line
  logic [N-1:0]  sharers [L];
  logic          own_v   [L];
  logic [NW-1:0] own     [L];
  logic [DW-1:0] l2d     [L];
  logic [DW-1:0] mem     [L];          // DRAM copy
  logic          busy    [L], granted [L];
  logic [NW-1:0] rq      [L];
  acq_e          rq_k    [L];
  logic [N-1:0]  probes  [L];          // probe acks still expected
  logic [N-1:0]  psend   [L];          // probes not yet sent (B slot was full)
  logic [NW-1:0] rr      [L];          // round-robin pointer for A, per line
  // ghost / checks
  logic [DW-1:0] last [L];             // value of the last store to the line
  logic          get_err, sc_err;
  logic [1:0]    sc_ev [N];            // ghost: SC this cycle (1 succeeded, 2 failed)
  logic          done  [L][N];         // ghost: core i's D$ request on line l completed
  logic [CW-1:0] wait_c [L][N], wait_ic [N];
  logic [1:0]    stc [N];              // cycles the L1 has stalled in a row

  // ---------------------------------------------------------------- next state
  always_ff @(posedge clk) begin
    if (rst) begin
      for (int l = 0; l < L; l++) begin
        for (int i = 0; i < N; i++) begin
          st[l][i] <= I; dat[l][i] <= '0; pend_st[l][i] <= 1'b0; pend_v[l][i] <= '0;
          pend_lr[l][i] <= 1'b0; wait_c[l][i] <= '0; done[l][i] <= 1'b0;
        end
        l2_v[l] <= 1'b0; sharers[l] <= '0; own_v[l] <= 1'b0; own[l] <= '0; l2d[l] <= '0;
        mem[l] <= '0; busy[l] <= 1'b0; granted[l] <= 1'b0; rq[l] <= '0; rq_k[l] <= NTOB;
        probes[l] <= '0; psend[l] <= '0; rr[l] <= '0; last[l] <= '0;
      end
      for (int i = 0; i < N; i++) begin
        resv[i] <= 1'b0; resv_l[i] <= 1'b0; wsl[i] <= 1'b0; ic_p[i] <= 1'b0; ic_l[i] <= 1'b0;
        a_v[i] <= 1'b0; b_v[i] <= 1'b0; c_v[i] <= 1'b0; d_v[i] <= 1'b0; e_v[i] <= 1'b0;
        a_k[i] <= NTOB; a_l[i] <= 1'b0; b_toN[i] <= 1'b0; b_l[i] <= 1'b0;
        c_k[i] <= PACK; c_d[i] <= '0; c_l[i] <= 1'b0; d_k[i] <= GDB; d_d[i] <= '0; d_l[i] <= 1'b0;
        e_l[i] <= 1'b0; wait_ic[i] <= '0; sc_ev[i] <= 2'd0; stc[i] <= '0;
      end
      get_err <= 1'b0; sc_err <= 1'b0;
    end else begin
      // working copies (blocking), written back at the end
      l1s_e st_n [L][N]; logic [DW-1:0] dat_n [L][N]; logic pst_n [L][N];
      logic [DW-1:0] pv_n [L][N]; logic plr_n [L][N];
      logic resv_n [N]; logic rsl_n [N]; logic wsl_n [N]; logic icp_n [N]; logic icl_n [N];
      logic a_vn [N]; acq_e a_kn [N]; logic a_ln [N];
      logic b_vn [N]; logic b_tn [N]; logic b_ln [N];
      logic c_vn [N]; c_e c_kn [N]; logic [DW-1:0] c_dn [N]; logic c_ln [N];
      logic d_vn [N]; d_e d_kn [N]; logic [DW-1:0] d_dn [N]; logic d_ln [N];
      logic e_vn [N]; logic e_ln [N];
      logic l2v_n [L]; logic [N-1:0] sh_n [L]; logic ov_n [L]; logic [NW-1:0] ow_n [L];
      logic [DW-1:0] l2_n [L]; logic [DW-1:0] mem_n [L];
      logic busy_n [L]; logic gr_n [L]; logic [NW-1:0] rq_n [L]; logic [NW-1:0] rr_n [L];
      acq_e rqk_n [L]; logic [N-1:0] pr_n [L]; logic [N-1:0] ps_n [L];
      logic [DW-1:0] last_n [L]; logic gerr_n, serr_n; logic [1:0] scev_n [N];
      logic fin [L][N]; logic fin_ic [N];   // a D$ / I$ request completed this cycle
      logic wrote [L]; int wr_core [L];     // a write to line l happened (by wr_core)
      logic stl [N];                        // the L1 stalls this cycle
      st_n = st; dat_n = dat; pst_n = pend_st; pv_n = pend_v; plr_n = pend_lr;
      resv_n = resv; rsl_n = resv_l; wsl_n = wsl; icp_n = ic_p; icl_n = ic_l;
      a_vn = a_v; a_kn = a_k; a_ln = a_l; b_vn = b_v; b_tn = b_toN; b_ln = b_l;
      c_vn = c_v; c_kn = c_k; c_dn = c_d; c_ln = c_l;
      d_vn = d_v; d_kn = d_k; d_dn = d_d; d_ln = d_l; e_vn = e_v; e_ln = e_l;
      l2v_n = l2_v; sh_n = sharers; ov_n = own_v; ow_n = own; l2_n = l2d; mem_n = mem;
      busy_n = busy; gr_n = granted; rq_n = rq; rqk_n = rq_k; pr_n = probes; ps_n = psend;
      rr_n = rr; last_n = last; gerr_n = get_err; serr_n = sc_err;
      for (int i = 0; i < N; i++) begin
        scev_n[i] = 2'd0; fin_ic[i] = 1'b0;
        stl[i] = stall[i] && stc[i] < 2'(STALL);
        for (int l = 0; l < L; l++) fin[l][i] = 1'b0;
      end
      for (int l = 0; l < L; l++) begin wrote[l] = 1'b0; wr_core[l] = 0; end

      // ======================= L2 =======================
      // C channel first (TileLink: C never waits for A)
      for (int i = 0; i < N; i++) if (c_vn[i] && !d_vn[i]) begin
        int l;
        l = int'(c_ln[i]);
        unique case (c_kn[i])
          REL, RELD: begin                       // voluntary release
            if (c_kn[i] == RELD) l2_n[l] = c_dn[i];
            sh_n[l][i] = 1'b0;
            if (ov_n[l] && ow_n[l] == NW'(i)) ov_n[l] = 1'b0;
            d_vn[i] = 1'b1; d_kn[i] = RACK; d_ln[i] = c_ln[i];
            c_vn[i] = 1'b0;
          end
          PACK, PACKD: begin                     // probe ack
            if (c_kn[i] == PACKD) l2_n[l] = c_dn[i];
            pr_n[l][i] = 1'b0;
            if (rqk_n[l] == NTOB || rqk_n[l] == GET) begin   // probe toB: owner -> sharer
              if (ov_n[l] && ow_n[l] == NW'(i)) begin ov_n[l] = 1'b0; sh_n[l][i] = 1'b1; end
            end else begin                       // probe toN
              sh_n[l][i] = 1'b0;
              if (ov_n[l] && ow_n[l] == NW'(i)) ov_n[l] = 1'b0;
            end
            c_vn[i] = 1'b0;
          end
        endcase
      end
      for (int l = 0; l < L; l++) begin
        // finish the transaction when all probes are sent and acked
        if (busy_n[l] && !gr_n[l] && pr_n[l] == '0 && ps_n[l] == '0) begin
          unique case (rqk_n[l])
            EVICT: begin                         // every copy is gone: write back, drop the line
              mem_n[l] = l2_n[l]; l2v_n[l] = 1'b0; busy_n[l] = 1'b0;
            end
            GET: if (!d_vn[rq_n[l]]) begin       // I$ read: current data, no state, no ack
              d_vn[rq_n[l]] = 1'b1; d_kn[rq_n[l]] = AAD; d_dn[rq_n[l]] = l2_n[l];
              d_ln[rq_n[l]] = 1'(l);
              if (l2_n[l] != last_n[l]) gerr_n = 1'b1;
              busy_n[l] = 1'b0;
            end
            default: if (!d_vn[rq_n[l]]) begin
              unique case (rqk_n[l])
                NTOB: begin
                  if (!ov_n[l] && (sh_n[l] & ~(N'(1) << rq_n[l])) == '0) begin   // nobody else: E
                    d_kn[rq_n[l]] = GDT; ov_n[l] = 1'b1; ow_n[l] = rq_n[l]; sh_n[l][rq_n[l]] = 1'b0;
                  end else begin
                    d_kn[rq_n[l]] = GDB; sh_n[l][rq_n[l]] = 1'b1;
                  end
                end
                NTOT: begin d_kn[rq_n[l]] = GDT; ov_n[l] = 1'b1; ow_n[l] = rq_n[l]; sh_n[l] = '0; end
                default: begin                   // BTOT
                  d_kn[rq_n[l]] = sh_n[l][rq_n[l]] ? GT : GDT;   // lost its copy meanwhile: data needed
                  ov_n[l] = 1'b1; ow_n[l] = rq_n[l]; sh_n[l] = '0;
                end
              endcase
              d_vn[rq_n[l]] = 1'b1; d_dn[rq_n[l]] = l2_n[l]; d_ln[rq_n[l]] = 1'(l); gr_n[l] = 1'b1;
            end
          endcase
        end
        // grant ack closes an acquire
        if (busy_n[l] && gr_n[l] && e_vn[rq_n[l]] && e_ln[rq_n[l]] == 1'(l)) begin
          e_vn[rq_n[l]] = 1'b0; busy_n[l] = 1'b0; gr_n[l] = 1'b0;
        end
        // accept a new request for this line (round robin among the cores
        // whose A slot holds a request for it), refill a missing line
        if (!busy_n[l]) begin
          for (int k = 0; k < N; k++) begin
            int i;
            i = (int'(rr_n[l]) + k) % N;
            if (!busy_n[l] && a_vn[i] && a_ln[i] == 1'(l)) begin
              logic [N-1:0] pm;
              busy_n[l] = 1'b1; gr_n[l] = 1'b0; rq_n[l] = NW'(i); rqk_n[l] = a_kn[i]; a_vn[i] = 1'b0;
              if (!l2v_n[l]) begin l2v_n[l] = 1'b1; l2_n[l] = mem_n[l]; end
              pm = '0;
              if (a_kn[i] == GET) begin
                if (ov_n[l]) pm[ow_n[l]] = 1'b1;  // also the requester's own D$
              end else if (a_kn[i] == NTOB) begin
                if (ov_n[l] && ow_n[l] != NW'(i)) pm[ow_n[l]] = 1'b1;
              end else begin
                pm = sh_n[l] & ~(N'(1) << i);
                if (ov_n[l] && ow_n[l] != NW'(i)) pm[ow_n[l]] = 1'b1;
              end
              pr_n[l] = pm; ps_n[l] = pm;
              rr_n[l] = NW'((i + 1) % N);
            end
          end
        end
        // L2 eviction of the line (back-invalidation), when idle
        if (!busy_n[l] && l2v_n[l] && l2_ev[l]) begin
          logic [N-1:0] pm;
          pm = sh_n[l];
          if (ov_n[l]) pm[ow_n[l]] = 1'b1;
          busy_n[l] = 1'b1; gr_n[l] = 1'b0; rqk_n[l] = EVICT;
          pr_n[l] = pm; ps_n[l] = pm;
        end
      end
      // send the probes whose B slot is free (shared by both lines)
      for (int l = 0; l < L; l++)
        for (int j = 0; j < N; j++) if (ps_n[l][j] && !b_vn[j]) begin
          b_vn[j] = 1'b1; b_ln[j] = 1'(l); b_tn[j] = !(rqk_n[l] == NTOB || rqk_n[l] == GET);
          ps_n[l][j] = 1'b0;
        end

      // ======================= L1s =======================
      for (int i = 0; i < N; i++) begin
        int l, m;
        // D: grants, release acks, I$ data
        if (d_vn[i] && !e_vn[i] && !stl[i]) begin
          l = int'(d_ln[i]);
          unique case (d_kn[i])
            GDB:  begin st_n[l][i] = S; dat_n[l][i] = d_dn[i]; e_vn[i] = 1'b1; e_ln[i] = d_ln[i]; fin[l][i] = 1'b1; end
            GDT:  begin st_n[l][i] = (st_n[l][i] == IS_D) ? E : M; dat_n[l][i] = d_dn[i];
                        e_vn[i] = 1'b1; e_ln[i] = d_ln[i]; fin[l][i] = 1'b1; end
            GT:   begin st_n[l][i] = M; e_vn[i] = 1'b1; e_ln[i] = d_ln[i]; fin[l][i] = 1'b1; end
            RACK: begin st_n[l][i] = I; fin[l][i] = 1'b1; end
            AAD:  begin icp_n[i] = 1'b0; fin_ic[i] = 1'b1; end
          endcase
          d_vn[i] = 1'b0;
          if (fin[l][i] && st_n[l][i] == M && pst_n[l][i]) begin    // the waiting store completes
            dat_n[l][i] = pv_n[l][i]; last_n[l] = pv_n[l][i]; pst_n[l][i] = 1'b0;
            wrote[l] = 1'b1; wr_core[l] = i;
          end
          if (fin[l][i] && st_n[l][i] inside {E, M} && plr_n[l][i]) begin   // the waiting LR completes
            resv_n[i] = 1'b1; rsl_n[i] = 1'(l); wsl_n[i] = 1'b0; plr_n[l][i] = 1'b0;
          end
        end
        // B: probes (answered in every state, also while waiting)
        if (b_vn[i] && !c_vn[i] && !stl[i]) begin
          l = int'(b_ln[i]);
          c_vn[i] = 1'b1; c_kn[i] = PACK; c_dn[i] = dat_n[l][i]; c_ln[i] = b_ln[i];
          unique case (st_n[l][i])
            M:    begin c_kn[i] = PACKD; st_n[l][i] = b_tn[i] ? I : S; end
            E:    st_n[l][i] = b_tn[i] ? I : S;
            S:    if (b_tn[i]) st_n[l][i] = I;
            SM_D: if (b_tn[i]) st_n[l][i] = IM_D;   // lost the copy: the grant will carry data
            default: ;                           // I, IS_D, IM_D, XI_A: no copy
          endcase
          if (rsl_n[i] == b_ln[i]) resv_n[i] = 1'b0;   // losing T on the reserved line ends the reservation
          b_vn[i] = 1'b0;
        end
        // core: a new D$ operation on line m (hits need no channel; misses
        // need the A slot, releases the C slot)
        m = int'(ol[i]);
        if (!pst_n[m][i] && !plr_n[m][i]) begin
          if (atom[i] == 2'd1) begin             // LR: needs T
            unique case (st_n[m][i])
              E, M: begin resv_n[i] = 1'b1; rsl_n[i] = ol[i]; wsl_n[i] = 1'b0; end
              S:    if (!a_vn[i]) begin a_vn[i] = 1'b1; a_kn[i] = BTOT; a_ln[i] = ol[i]; st_n[m][i] = SM_D; plr_n[m][i] = 1'b1; end
              I:    if (!a_vn[i]) begin a_vn[i] = 1'b1; a_kn[i] = NTOT; a_ln[i] = ol[i]; st_n[m][i] = IM_D; plr_n[m][i] = 1'b1; end
              default: ;
            endcase
          end else if (atom[i] == 2'd2) begin    // SC
            if (resv_n[i] && rsl_n[i] == ol[i] && st_n[m][i] inside {E, M}) begin
              if (wsl_n[i]) serr_n = 1'b1;
              st_n[m][i] = M; dat_n[m][i] = sval[i]; last_n[m] = sval[i];
              wrote[m] = 1'b1; wr_core[m] = i; scev_n[i] = 2'd1;
            end else scev_n[i] = 2'd2;
            resv_n[i] = 1'b0;
          end else begin
            unique case (op[i])
              2'd1: if (st_n[m][i] == I && !a_vn[i]) begin a_vn[i] = 1'b1; a_kn[i] = NTOB; a_ln[i] = ol[i]; st_n[m][i] = IS_D; end
              2'd2: unique case (st_n[m][i])
                      E, M: begin st_n[m][i] = M; dat_n[m][i] = sval[i]; last_n[m] = sval[i]; wrote[m] = 1'b1; wr_core[m] = i; end
                      S:    if (!a_vn[i]) begin a_vn[i] = 1'b1; a_kn[i] = BTOT; a_ln[i] = ol[i]; st_n[m][i] = SM_D; pst_n[m][i] = 1'b1; pv_n[m][i] = sval[i]; end
                      I:    if (!a_vn[i]) begin a_vn[i] = 1'b1; a_kn[i] = NTOT; a_ln[i] = ol[i]; st_n[m][i] = IM_D; pst_n[m][i] = 1'b1; pv_n[m][i] = sval[i]; end
                      default: ;
                    endcase
              2'd3: if (!c_vn[i]) begin
                      unique case (st_n[m][i])
                        S, E: begin c_vn[i] = 1'b1; c_kn[i] = REL;  c_ln[i] = ol[i]; st_n[m][i] = XI_A; end
                        M:    begin c_vn[i] = 1'b1; c_kn[i] = RELD; c_dn[i] = dat_n[m][i]; c_ln[i] = ol[i]; st_n[m][i] = XI_A; end
                        default: ;
                      endcase
                      if (rsl_n[i] == ol[i]) resv_n[i] = 1'b0;
                    end
              default: ;
            endcase
          end
        end
        // I$ read (needs the A slot)
        if (fetch[i] && !a_vn[i] && !icp_n[i]) begin
          a_vn[i] = 1'b1; a_kn[i] = GET; a_ln[i] = fl[i]; icp_n[i] = 1'b1; icl_n[i] = fl[i];
        end
      end
      // a write to a line ends the guarantee of every reservation on that line
      // ("somebody wrote"), and the writer's own reservation
      for (int l = 0; l < L; l++) if (wrote[l]) begin
        for (int j = 0; j < N; j++) if (rsl_n[j] == 1'(l)) wsl_n[j] = 1'b1;
        if (rsl_n[wr_core[l]] == 1'(l)) resv_n[wr_core[l]] = 1'b0;
      end

      // cycles the current request has been waiting (restarts when a request
      // completes, also if the core starts the next one in the same cycle)
      for (int l = 0; l < L; l++)
        for (int i = 0; i < N; i++) begin
          wait_c[l][i] <= (fin[l][i] || !(st[l][i] inside {IS_D, IM_D, SM_D, XI_A})) ? '0 :
                          (wait_c[l][i] == '1) ? wait_c[l][i] : wait_c[l][i] + 1'b1;
          done[l][i] <= fin[l][i];
        end
      for (int i = 0; i < N; i++)
        stc[i] <= stl[i] ? stc[i] + 2'd1 : 2'd0;
      for (int i = 0; i < N; i++)
        wait_ic[i] <= (fin_ic[i] || !ic_p[i]) ? '0 : (wait_ic[i] == '1) ? wait_ic[i] : wait_ic[i] + 1'b1;
      st <= st_n; dat <= dat_n; pend_st <= pst_n; pend_v <= pv_n; pend_lr <= plr_n;
      resv <= resv_n; resv_l <= rsl_n; wsl <= wsl_n; ic_p <= icp_n; ic_l <= icl_n;
      a_v <= a_vn; a_k <= a_kn; a_l <= a_ln; b_v <= b_vn; b_toN <= b_tn; b_l <= b_ln;
      c_v <= c_vn; c_k <= c_kn; c_d <= c_dn; c_l <= c_ln;
      d_v <= d_vn; d_k <= d_kn; d_d <= d_dn; d_l <= d_ln; e_v <= e_vn; e_l <= e_ln;
      l2_v <= l2v_n; sharers <= sh_n; own_v <= ov_n; own <= ow_n; l2d <= l2_n; mem <= mem_n;
      busy <= busy_n; granted <= gr_n; rq <= rq_n; rq_k <= rqk_n; probes <= pr_n; psend <= ps_n;
      rr <= rr_n; last <= last_n; get_err <= gerr_n; sc_err <= serr_n; sc_ev <= scev_n;
    end
  end

  // ---------------------------------------------------------------- properties
  always_comb if (!rst) begin
    for (int l = 0; l < L; l++) begin
      int nw, nr;
      nw = 0; nr = 0;
      for (int i = 0; i < N; i++) begin
        if (st[l][i] inside {E, M}) nw++;
        if (st[l][i] inside {S, SM_D}) nr++;
      end
      // single writer / multiple readers, per line
      assert (nw <= 1);
      assert (nw == 0 || nr == 0);
      // data value: every valid copy holds the line's last stored value
      for (int i = 0; i < N; i++)
        if (st[l][i] inside {S, E, M, SM_D}) assert (dat[l][i] == last[l]);
      // the L2 copy is current unless an L1 owns the line; memory is current
      // when the L2 does not hold the line
      if (l2_v[l] && !own_v[l]) assert (l2d[l] == last[l]);
      if (!l2_v[l]) assert (mem[l] == last[l]);
      // inclusion: no L1 copy without the L2 line
      if (!l2_v[l]) for (int i = 0; i < N; i++) assert (!(st[l][i] inside {S, E, M, SM_D}));
      // no request on either line waits forever (also while the other line is busy)
      for (int i = 0; i < N; i++) assert (wait_c[l][i] < LIM);
    end
    // an I$ read returns the last stored value; an SC succeeds only without
    // an intervening write to its line
    assert (!get_err);
    assert (!sc_err);
    for (int i = 0; i < N; i++) assert (wait_ic[i] < LIM);
  end

  // reachability
  logic busy_q [L]; acq_e rqk_q [L];
  always_ff @(posedge clk)          // reset too: the covers must not start from arbitrary values
    if (rst) for (int l = 0; l < L; l++) begin busy_q[l] <= 1'b0; rqk_q[l] <= NTOB; end
    else begin busy_q <= busy; rqk_q <= rq_k; end
  always_comb if (!rst) begin
    int np;
    // two acquires on different lines in flight at once
    cover (busy[0] && busy[1] && rq_k[0] inside {NTOB, NTOT, BTOT} && rq_k[1] inside {NTOB, NTOT, BTOT}
           && rq[0] != rq[1]);
    // an L2 eviction of line 0 completed while line 1 has an active acquire
    cover (busy_q[0] && rqk_q[0] == EVICT && !busy[0] && !l2_v[0]
           && busy_q[1] && busy[1] && rq_k[1] inside {NTOB, NTOT, BTOT});
    // a request on line 0 completed while line 1 was busy with another core's acquire
    cover (done[0][0] && busy_q[1] && rqk_q[1] inside {NTOB, NTOT, BTOT} && rq[1] != '0);
    // the two lines owned (M) by different cores
    cover (st[0][0] == M && st[1][1] == M);
    // only with back-pressure (STALL > 0): a probe waits for a B slot holding
    // the other line's probe; a core's C slot holds a message for one line
    // while its D slot holds one for the other
    if (STALL > 0) cover (psend[0] != '0 && b_v[0] && b_l[0] == 1'b1);
    if (STALL > 0) cover (c_v[0] && d_v[0] && c_l[0] != d_l[0]);
    // an SC on line 1 succeeded
    cover (sc_ev[0] == 2'd1 && resv_l[0] == 1'b1);
    // with 3+ cores: a write / upgrade probing two sharers at once
    np = 0;
    for (int i = 0; i < N; i++) if (probes[1][i]) np++;
    if (N >= 3) cover (busy[1] && rq_k[1] inside {NTOT, BTOT} && np >= 2);
  end
endmodule
