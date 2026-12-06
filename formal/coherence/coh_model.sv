// Abstract model of the Kuzgun coherence protocol (multicore design, v0):
// MESI L1s, an inclusive L2 with a precise directory, TileLink-C-like
// channels A (acquire), B (probe), C (probe ack / release), D (grant /
// release ack), E (grant ack); one active transaction per line at the L2.
// One cache line, DW-bit data, N cores.  Each cycle every core may start a
// load, a store (value chosen by the solver) or an eviction.
// Properties: single writer / multiple readers, data value (a load returns
// the last stored value), bounded completion of every request (no deadlock).
module coh_model #(
  parameter int N  = 2,
  parameter int DW = 2,
  parameter int LIM = 40           // bound on cycles a request may wait
) (
  input logic              clk,
  input logic [1:0]        op   [N],   // 0 none, 1 load, 2 store, 3 evict
  input logic [DW-1:0]     sval [N]    // value of a store
);
  localparam int NW = (N > 1) ? $clog2(N) : 1;

  // ---------------------------------------------------------------- reset
  logic rst = 1'b1;
  always_ff @(posedge clk) rst <= 1'b0;

  // ---------------------------------------------------------------- encodings
  typedef enum logic [2:0] { I, S, E, M, IS_D, IM_D, SM_D, XI_A } l1s_e;
  typedef enum logic [1:0] { NTOB, NTOT, BTOT } acq_e;
  typedef enum logic [1:0] { PACK, PACKD, REL, RELD } c_e;
  typedef enum logic [1:0] { GDB, GDT, GT, RACK } d_e;

  // ---------------------------------------------------------------- state
  l1s_e              st   [N];
  logic [DW-1:0]     dat  [N];
  logic              pend_st [N];       // a store waits for T permission
  logic [DW-1:0]     pend_v  [N];
  // channels (one entry each)
  logic a_v [N];  acq_e a_k [N];
  logic b_v [N];  logic b_toN [N];
  logic c_v [N];  c_e   c_k [N];  logic [DW-1:0] c_d [N];
  logic d_v [N];  d_e   d_k [N];  logic [DW-1:0] d_d [N];
  logic e_v [N];
  // L2
  logic [N-1:0]  sharers;
  logic          own_v;
  logic [NW-1:0] own;
  logic [DW-1:0] l2d;
  logic          busy, granted;
  logic [NW-1:0] rq;
  acq_e          rq_k;
  logic [N-1:0]  probes;               // probe acks still expected
  logic [NW-1:0] rr;                   // round-robin pointer for A
  // ghost
  logic [DW-1:0] last;                 // value of the last store
  int            wait_c [N];

  // ---------------------------------------------------------------- next state
  always_ff @(posedge clk) begin
    if (rst) begin
      for (int i = 0; i < N; i++) begin
        st[i] <= I; dat[i] <= '0; pend_st[i] <= 1'b0; pend_v[i] <= '0;
        a_v[i] <= 1'b0; b_v[i] <= 1'b0; c_v[i] <= 1'b0; d_v[i] <= 1'b0; e_v[i] <= 1'b0;
        a_k[i] <= NTOB; b_toN[i] <= 1'b0; c_k[i] <= PACK; c_d[i] <= '0; d_k[i] <= GDB; d_d[i] <= '0;
        wait_c[i] <= 0;
      end
      sharers <= '0; own_v <= 1'b0; own <= '0; l2d <= '0; busy <= 1'b0; granted <= 1'b0;
      rq <= '0; rq_k <= NTOB; probes <= '0; rr <= '0; last <= '0;
    end else begin
      // working copies (blocking), written back at the end
      l1s_e st_n [N]; logic [DW-1:0] dat_n [N]; logic pst_n [N]; logic [DW-1:0] pv_n [N];
      logic a_vn [N]; acq_e a_kn [N]; logic b_vn [N]; logic b_tn [N];
      logic c_vn [N]; c_e c_kn [N]; logic [DW-1:0] c_dn [N];
      logic d_vn [N]; d_e d_kn [N]; logic [DW-1:0] d_dn [N]; logic e_vn [N];
      logic [N-1:0] sh_n; logic ov_n; logic [NW-1:0] ow_n; logic [DW-1:0] l2_n;
      logic busy_n, gr_n; logic [NW-1:0] rq_n, rr_n; acq_e rqk_n; logic [N-1:0] pr_n;
      logic [DW-1:0] last_n;
      logic fin [N];                         // a request of core i completed this cycle
      st_n = st; dat_n = dat; pst_n = pend_st; pv_n = pend_v;
      a_vn = a_v; a_kn = a_k; b_vn = b_v; b_tn = b_toN; c_vn = c_v; c_kn = c_k; c_dn = c_d;
      d_vn = d_v; d_kn = d_k; d_dn = d_d; e_vn = e_v;
      sh_n = sharers; ov_n = own_v; ow_n = own; l2_n = l2d;
      busy_n = busy; gr_n = granted; rq_n = rq; rqk_n = rq_k; pr_n = probes; rr_n = rr;
      last_n = last;

      // ======================= L2 =======================
      // C channel first (TileLink: C never waits for A)
      for (int i = 0; i < N; i++) if (c_vn[i] && !d_vn[i]) begin
        unique case (c_kn[i])
          REL, RELD: begin                       // voluntary release
            if (c_kn[i] == RELD) l2_n = c_dn[i];
            sh_n[i] = 1'b0;
            if (ov_n && ow_n == NW'(i)) ov_n = 1'b0;
            // a probe to this core in flight is answered "no copy" later
            d_vn[i] = 1'b1; d_kn[i] = RACK;
            c_vn[i] = 1'b0;
          end
          PACK, PACKD: begin                     // probe ack
            if (c_kn[i] == PACKD) l2_n = c_dn[i];
            pr_n[i] = 1'b0;
            if (rqk_n == NTOB) begin             // probe toB: owner -> sharer
              if (ov_n && ow_n == NW'(i)) begin ov_n = 1'b0; sh_n[i] = 1'b1; end
            end else begin                       // probe toN
              sh_n[i] = 1'b0;
              if (ov_n && ow_n == NW'(i)) ov_n = 1'b0;
            end
            c_vn[i] = 1'b0;
          end
        endcase
      end
      // grant when all probe acks are in
      if (busy_n && !gr_n && pr_n == '0 && !d_vn[rq_n]) begin
        unique case (rqk_n)
          NTOB: begin
            if (!ov_n && (sh_n & ~(N'(1) << rq_n)) == '0) begin   // nobody else: E
              d_kn[rq_n] = GDT; ov_n = 1'b1; ow_n = rq_n; sh_n[rq_n] = 1'b0;
            end else begin
              d_kn[rq_n] = GDB; sh_n[rq_n] = 1'b1;
            end
          end
          NTOT: begin d_kn[rq_n] = GDT; ov_n = 1'b1; ow_n = rq_n; sh_n = '0; end
          BTOT: begin
            d_kn[rq_n] = sh_n[rq_n] ? GT : GDT;  // lost its copy meanwhile: data needed
            ov_n = 1'b1; ow_n = rq_n; sh_n = '0;
          end
        endcase
        d_vn[rq_n] = 1'b1; d_dn[rq_n] = l2_n; gr_n = 1'b1;
      end
      // grant ack closes the transaction
      if (busy_n && gr_n && e_vn[rq_n]) begin e_vn[rq_n] = 1'b0; busy_n = 1'b0; gr_n = 1'b0; end
      // accept a new acquire (round robin), send probes
      if (!busy_n) begin
        for (int k = 0; k < N; k++) begin
          int i;
          i = (int'(rr_n) + k) % N;
          if (!busy_n && a_vn[i]) begin
            logic [N-1:0] pm;
            busy_n = 1'b1; gr_n = 1'b0; rq_n = NW'(i); rqk_n = a_kn[i]; a_vn[i] = 1'b0;
            pm = '0;
            if (a_kn[i] == NTOB) begin
              if (ov_n && ow_n != NW'(i)) pm[ow_n] = 1'b1;
            end else begin
              pm = sh_n & ~(N'(1) << i);
              if (ov_n && ow_n != NW'(i)) pm[ow_n] = 1'b1;
            end
            for (int j = 0; j < N; j++) if (pm[j]) begin
              b_vn[j] = 1'b1; b_tn[j] = (a_kn[i] != NTOB);
            end
            pr_n = pm;
            rr_n = NW'((i + 1) % N);
          end
        end
      end

      // ======================= L1s =======================
      for (int i = 0; i < N; i++) begin
        fin[i] = 1'b0;
        // D: grants and release acks
        if (d_vn[i] && !e_vn[i]) begin
          fin[i] = 1'b1;
          unique case (d_kn[i])
            GDB:  begin st_n[i] = S; dat_n[i] = d_dn[i]; e_vn[i] = 1'b1; end
            GDT:  begin st_n[i] = (st_n[i] == IS_D) ? E : M; dat_n[i] = d_dn[i]; e_vn[i] = 1'b1; end
            GT:   begin st_n[i] = M; e_vn[i] = 1'b1; end
            RACK: begin st_n[i] = I; end
          endcase
          d_vn[i] = 1'b0;
          if (st_n[i] == M && pst_n[i]) begin    // the waiting store completes
            dat_n[i] = pv_n[i]; last_n = pv_n[i]; pst_n[i] = 1'b0;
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
          b_vn[i] = 1'b0;
        end
        // core: a new operation in a stable state
        if (!a_vn[i] && !c_vn[i] && !pst_n[i]) begin
          unique case (op[i])
            2'd1: if (st_n[i] == I) begin a_vn[i] = 1'b1; a_kn[i] = NTOB; st_n[i] = IS_D; end
            2'd2: unique case (st_n[i])
                    E, M: begin st_n[i] = M; dat_n[i] = sval[i]; last_n = sval[i]; end
                    S:    begin a_vn[i] = 1'b1; a_kn[i] = BTOT; st_n[i] = SM_D; pst_n[i] = 1'b1; pv_n[i] = sval[i]; end
                    I:    begin a_vn[i] = 1'b1; a_kn[i] = NTOT; st_n[i] = IM_D; pst_n[i] = 1'b1; pv_n[i] = sval[i]; end
                    default: ;
                  endcase
            2'd3: unique case (st_n[i])
                    S, E: begin c_vn[i] = 1'b1; c_kn[i] = REL;  st_n[i] = XI_A; end
                    M:    begin c_vn[i] = 1'b1; c_kn[i] = RELD; c_dn[i] = dat_n[i]; st_n[i] = XI_A; end
                    default: ;
                  endcase
            default: ;
          endcase
        end
      end

      // cycles the current request has been waiting (restarts when a request
      // completes, also if the core starts the next one in the same cycle)
      for (int i = 0; i < N; i++)
        wait_c[i] <= (fin[i] || !(st[i] inside {IS_D, IM_D, SM_D, XI_A})) ? 0 : wait_c[i] + 1;
      st <= st_n; dat <= dat_n; pend_st <= pst_n; pend_v <= pv_n;
      a_v <= a_vn; a_k <= a_kn; b_v <= b_vn; b_toN <= b_tn; c_v <= c_vn; c_k <= c_kn; c_d <= c_dn;
      d_v <= d_vn; d_k <= d_kn; d_d <= d_dn; e_v <= e_vn;
      sharers <= sh_n; own_v <= ov_n; own <= ow_n; l2d <= l2_n;
      busy <= busy_n; granted <= gr_n; rq <= rq_n; rq_k <= rqk_n; probes <= pr_n; rr <= rr_n;
      last <= last_n;
    end
  end

  // ---------------------------------------------------------------- properties
  always_comb if (!rst) begin
    int nw, nr;
    nw = 0; nr = 0;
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
    // the L2 copy is current unless an L1 owns the line
    if (!own_v) assert (l2d == last);
    // no request waits forever
    for (int i = 0; i < N; i++) assert (wait_c[i] < LIM);
  end

  // reachability
  l1s_e st_q [N];
  always_ff @(posedge clk) st_q <= st;
  always_comb if (!rst) begin
    cover (st[0] == M && st[1] == I);
    cover (st[0] == S && st[1] == S);
    // upgrade race: an S -> M upgrade loses its copy to another writer and
    // completes with data
    for (int i = 0; i < N; i++) cover (st_q[i] == IM_D && st[i] == M && pend_st[i] == 1'b0 && wait_c[i] == 0);
    cover (st_q[0] == SM_D && st[0] == IM_D);
  end
endmodule
