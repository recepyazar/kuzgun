// ============================================================================
// Coherent L2 (LLC + directory), multicore M3 — version 2.
//   * inclusive: every line in an L1 D$ is also here; each line keeps a
//     precise directory: sharers (B copies) and an owner (T copy, E or M)
//   * MESI in the L1s, TileLink-C style channels A..E (kz_pkg coh_*_t,
//     plans/tr/coherence_spec.md); the protocol is the one proven in
//     formal/coherence (one active transaction per LINE)
//   * NT transaction slots work on different lines at the same time (v1
//     served one transaction at a time); an A request is accepted only if no
//     slot works on its line (as request or as victim) and a slot is free
//   * a slot reserves its way from the lookup on; victims are chosen among
//     the other ways, so two slots never take the same one
//   * the C channel (ProbeAck, Release) is accepted in every state: a
//     transaction may wait on C, never the other way round (priority
//     E > D > C > B > A); probes go into a per-hart queue
//   * data array in a 1R1W SRAM (kz_sram_dp): a Grant reads it in the cycle
//     it is chosen and the D output takes the data from the SRAM a cycle
//     later (the D registers hold it while the L1 is not ready); a victim
//     writeback reads it into a buffer first
//   * tags in a 1R1W SRAM (a set per word, a write mask per way); valid
//     bits and the small directory state (dirty, sharers, owner) in flops.
//     The read port serves a new A request (its slot keeps the set's tags,
//     refills of that set are applied to the copy) and the C channel, which
//     goes first: a C message reads the tags when it is accepted and takes
//     effect one cycle later (stage 2: way, directory, data, probe acks,
//     ReleaseAck); its data waits in a one-entry buffer when a refill writes
//     the data array in that cycle
// Slot: lookup -> [victim: back-invalidate its L1 copies, write it back if
// dirty] -> [miss: DRAM read, id = slot] -> [Probe owner / sharers] ->
// Grant / AccessAckData -> [GrantAck with sink = slot] -> free.
// ============================================================================
module kz_l2c
  import kz_pkg::*;
#(
  parameter int N    = NUM_HARTS,
  parameter int SETS = 64,
  parameter int WAYS = 4,
  parameter int NT   = 8                           // transaction slots (<= 16: sink / DRAM id)
) (
  input  logic      clk,
  input  logic      rst_n,
  // D$ of each hart: A, B, C, D, E
  input  coh_a_t    dc_a [N],
  output logic      dc_a_rdy [N],
  output coh_b_t    dc_b [N],
  input  logic      dc_b_rdy [N],
  input  coh_c_t    dc_c [N],
  output logic      dc_c_rdy [N],
  output coh_d_t    dc_d [N],
  input  logic      dc_d_rdy [N],
  input  coh_e_t    dc_e [N],
  output logic      dc_e_rdy [N],
  // I$ of each hart: A (Get) and D (AccessAckData)
  input  coh_a_t    ic_a [N],
  output logic      ic_a_rdy [N],
  output coh_d_t    ic_d [N],
  input  logic      ic_d_rdy [N],
  // memory
  output line_req_t dn_req,
  input  line_rsp_t dn_rsp
);
  localparam int IW   = $clog2(SETS);
  localparam int WW   = (WAYS > 1) ? $clog2(WAYS) : 1;
  localparam int TAGW = 50 - IW;
  localparam int NHW  = (N > 1) ? $clog2(N) : 1;
  localparam int NS   = 2 * N;                     // A sources: 2h = I$, 2h + 1 = D$
  localparam int NSW  = $clog2(NS);
  localparam int TW   = $clog2(NT);
  localparam int BQ   = NT;                        // probe queue depth per hart
  localparam int BQW  = $clog2(BQ);
  typedef logic [49:0] line_t;

  // ---------------------------------------------------------------- arrays
  logic            l_v     [SETS][WAYS];
  // tag array: 1R1W SRAM, a set per word, way w in bits [w*TAGW +: TAGW]
  logic                 tr_re, tw_we;
  logic [IW-1:0]        tr_a, tw_a;
  logic [WAYS*TAGW-1:0] tr_q, tw_d;
  logic [WAYS-1:0]      tw_m;
  kz_sram_dp #(.DEPTH(SETS), .WIDTH(WAYS * TAGW), .NSLICE(WAYS)) u_tag (
    .clk, .re(tr_re), .raddr(tr_a), .rdata(tr_q), .we(tw_we), .waddr(tw_a), .wdata(tw_d), .wmask(tw_m)
  );
  logic            lf_v;                           // the refill of last cycle (patches a row read then)
  logic [IW-1:0]   lf_s;
  logic [WW-1:0]   lf_w;
  logic [TAGW-1:0] lf_tag;
  logic            l_dirty [SETS][WAYS];           // differs from memory
  logic [N-1:0]    l_shr   [SETS][WAYS];           // L1s with a B copy
  logic            l_ov    [SETS][WAYS];           // an L1 has T
  logic [NHW-1:0]  l_own   [SETS][WAYS];
  // data array: 1R1W SRAM, word = set * WAYS + way
  logic                dr_re, dw_we;
  logic [IW+WW-1:0]    dr_a, dw_a;
  logic [511:0]        dr_q, dw_d;
  kz_sram_dp #(.DEPTH(SETS * WAYS), .WIDTH(512), .NSLICE(1)) u_data (
    .clk, .re(dr_re), .raddr(dr_a), .rdata(dr_q), .we(dw_we), .waddr(dw_a), .wdata(dw_d), .wmask(1'b1)
  );
  logic [N-1:0]        dd_new, id_new;               // the D / I$ D output was granted last cycle: data = dr_q
  logic [511:0]        dd_dat [N], id_dat [N];       // its data, held while the L1 is not ready
  logic                wb_v, wb_ld;                  // victim writeback buffer full / being loaded
  logic [$clog2(NT)-1:0] wb_slot;                       // its slot
  logic [511:0]        wb_d;
  logic [WAYS-1:0] l_rr    [SETS];                 // victim pointer (one-hot rotation)

  function automatic logic [IW-1:0]   set_of(input line_t l); return l[IW-1:0]; endfunction
  function automatic logic [TAGW-1:0] tag_of(input line_t l); return l[49 -: TAGW]; endfunction

  // ---------------------------------------------------------------- slots
  typedef enum logic [3:0] { S_FREE, S_LOOK, S_VISS, S_VPROBE, S_VWB, S_FREQ, S_FWAIT, S_DECIDE,
                             S_PISS, S_PROBE, S_GRANT, S_WAITE } st_e;
  st_e              x_st   [NT];
  a_op_e            x_op   [NT];
  logic             x_ic   [NT];                   // request from an I$ (Get)
  logic [NHW-1:0]   x_h    [NT];                   // requesting hart
  logic [SRC_W-1:0] x_src  [NT];
  line_t            x_line [NT];
  line_t            x_vl   [NT];                   // victim line
  logic             x_vact [NT];                   // victim line is live (blocks requests to it)
  logic [WW-1:0]    x_way  [NT];
  logic             x_wres [NT];                   // x_way reserved
  logic [N-1:0]     x_pend [NT];                   // probe acks still expected
  logic             x_ton  [NT];                   // probes to issue: toN (else toB)
  line_t            x_pl   [NT];                   // line the probes are about
  logic [TAGW-1:0]  x_row  [NT][WAYS];             // tags of its set (S_LOOK)
  logic             x_rnew [NT];                   // ... arrive from the SRAM this cycle
  // C stage 2
  logic             c2_v;
  coh_c_t           c2;
  logic [NHW-1:0]   c2_h;
  // C data waiting for the data array's write port
  logic             q_v;
  logic [IW+WW-1:0] q_a;
  logic [511:0]     q_d;

  // ---------------------------------------------------------------- per-hart outputs
  coh_b_t           bq     [N][BQ];                // probe queue
  logic [BQW:0]     bq_n   [N];
  coh_d_t           dd_q   [N];                    // D to the D$
  coh_d_t           id_q   [N];                    // D to the I$
  logic             ra_v   [N];                    // ReleaseAck owed
  logic [SRC_W-1:0] ra_src [N];
  logic [NHW-1:0]   c_rr;
  logic [NSW-1:0]   a_rr;

  for (genvar h = 0; h < N; h++) begin : g_out
    assign dc_b[h] = bq_n[h] != 0 ? bq[h][0] : '0;
    always_comb begin
      dc_d[h] = dd_q[h]; dc_d[h].data = dd_new[h] ? dr_q : dd_dat[h];
      ic_d[h] = id_q[h]; ic_d[h].data = id_new[h] ? dr_q : id_dat[h];
    end
  end

  // the tags just read from the SRAM, with last cycle's refill applied
  function automatic logic [TAGW-1:0] rd_tag(input logic [IW-1:0] st, input int i);
    rd_tag = (lf_v && lf_s == st && int'(lf_w) == i) ? lf_tag : tr_q[i*TAGW +: TAGW];
  endfunction
  function automatic logic [TAGW-1:0] row_tag(input int t, input int i);
    row_tag = x_rnew[t] ? rd_tag(set_of(x_line[t]), i) : x_row[t][i];
  endfunction
  // slot t's line in its set (S_LOOK)
  function automatic logic hit_of(input int t, output logic [WW-1:0] w);
    hit_of = 1'b0; w = '0;
    for (int i = 0; i < WAYS; i++)
      if (l_v[set_of(x_line[t])][i] && row_tag(t, i) == tag_of(x_line[t])) begin hit_of = 1'b1; w = WW'(i); end
  endfunction
  // the C message in stage 2 (tags read in stage 1)
  function automatic logic c2_hit(output logic [WW-1:0] w);
    c2_hit = 1'b0; w = '0;
    for (int i = 0; i < WAYS; i++)
      if (l_v[set_of(c2.line)][i] && rd_tag(set_of(c2.line), i) == tag_of(c2.line)) begin c2_hit = 1'b1; w = WW'(i); end
  endfunction
  // way w of set s is reserved by some slot
  function automatic logic way_res(input logic [IW-1:0] s, input logic [WW-1:0] w);
    way_res = 1'b0;
    for (int t = 0; t < NT; t++)
      if (x_st[t] != S_FREE && x_wres[t] && set_of(x_line[t]) == s && x_way[t] == w) way_res = 1'b1;
  endfunction
  // some slot works on line l (as request or as live victim)
  function automatic logic line_busy(input line_t l);
    line_busy = 1'b0;
    for (int t = 0; t < NT; t++)
      if (x_st[t] != S_FREE && (x_line[t] == l || (x_vact[t] && x_vl[t] == l))) line_busy = 1'b1;
  endfunction

  // ---------------------------------------------------------------- free slot
  logic          t_free_v;
  logic [TW-1:0] t_free;
  always_comb begin
    t_free_v = 1'b0; t_free = '0;
    for (int t = NT - 1; t >= 0; t--) if (x_st[t] == S_FREE) begin t_free_v = 1'b1; t_free = TW'(t); end
  end

  logic           c_go;                // a C message is accepted (stage 1)
  logic [NHW-1:0] c_h;

  // ---------------------------------------------------------------- A arbiter
  logic           a_go;
  logic [NSW-1:0] a_pick;
  coh_a_t         a_req;
  // (locals declared and defaulted at the top: loop-local variables became
  // latches in Verilator 5.028, which made results depend on evaluation order)
  always_comb begin
    int     s;
    coh_a_t r;
    s = 0; r = '0;
    a_go = 1'b0; a_pick = '0; a_req = '0;
    for (int h = 0; h < N; h++) begin ic_a_rdy[h] = 1'b0; dc_a_rdy[h] = 1'b0; end
    if (t_free_v && !c_go)                   // (the tag read port: C goes first)
      for (int k = NS - 1; k >= 0; k--) begin
        s = (int'(a_rr) + k) % NS;
        r = '0;
        // (selected by loop, not by a computed index: with N not a power of
        // two Verilator 5.028 turns the indexed read into a latch)
        for (int h = 0; h < N; h++) begin
          if (s == 2 * h)     r = ic_a[h];
          if (s == 2 * h + 1) r = dc_a[h];
        end
        if (r.valid && !line_busy(r.line)) begin a_go = 1'b1; a_pick = NSW'(s); end
      end
    for (int h = 0; h < N; h++) begin
      if (int'(a_pick) == 2 * h)     a_req = ic_a[h];
      if (int'(a_pick) == 2 * h + 1) a_req = dc_a[h];
    end
    for (int h = 0; h < N; h++) begin
      ic_a_rdy[h] = a_go && int'(a_pick) == 2 * h;
      dc_a_rdy[h] = a_go && int'(a_pick) == 2 * h + 1;
    end
  end

  // ---------------------------------------------------------------- C arbiter (always)
  always_comb begin
    c_go = 1'b0; c_h = '0;
    for (int k = N - 1; k >= 0; k--) begin
      int h;
      h = (int'(c_rr) + k) % N;
      // a Release waits for the ReleaseAck of the previous one (also while
      // that one is in stage 2); one C with data in stage 2 / the buffer
      if (dc_c[h].valid &&
          (dc_c[h].op inside {C_PACK, C_PACKD} ||
           (!ra_v[h] && !(c2_v && c2_h == NHW'(h) && c2.op inside {C_REL, C_RELD}))) &&
          !(dc_c[h].op inside {C_PACKD, C_RELD} && (q_v || (c2_v && c2.op inside {C_PACKD, C_RELD}))))
        begin c_go = 1'b1; c_h = NHW'(h); end
    end
    for (int h = 0; h < N; h++) dc_c_rdy[h] = c_go && int'(c_h) == h;
  end

  // E: a GrantAck closes the slot named by its sink
  always_comb for (int h = 0; h < N; h++) dc_e_rdy[h] = 1'b1;

  // ---------------------------------------------------------------- one slot per cycle for: probe issue, grant, memory
  logic          pi_go, gr_go, mm_go, vr_go;
  logic [TW-1:0] pi_t, gr_t, mm_t, vr_t;
  logic [TW-1:0] pi_rr, gr_rr, mm_rr, lk_rr;
  always_comb begin
    int   t;
    logic ok;
    t = 0; ok = 1'b0;
    pi_go = 1'b0; pi_t = '0; gr_go = 1'b0; gr_t = '0; mm_go = 1'b0; mm_t = '0; vr_go = 1'b0; vr_t = '0;
    for (int k = NT - 1; k >= 0; k--) begin
      t = (int'(pi_rr) + k) % NT;
      if (x_st[t] == S_VISS || x_st[t] == S_PISS) begin
        ok = 1'b1;                                 // room in every target hart's probe queue
        for (int h = 0; h < N; h++) if (x_pend[t][h] && bq_n[h] == (BQW+1)'(BQ)) ok = 1'b0;
        if (ok) begin pi_go = 1'b1; pi_t = TW'(t); end
      end
    end
    for (int k = NT - 1; k >= 0; k--) begin
      t = (int'(gr_rr) + k) % NT;
      if (x_st[t] == S_GRANT) begin
        if (x_ic[t]) ok = !id_q[x_h[t]].valid || ic_d_rdy[x_h[t]];
        else         ok = (!dd_q[x_h[t]].valid || dc_d_rdy[x_h[t]]) && !ra_v[x_h[t]] &&
                          !(c_go && dc_c[c_h].line == x_line[t]) &&  // a Release of this line goes first
                          !(c2_v && c2.line == x_line[t]);
        ok = ok && !(q_v && q_a == {set_of(x_line[t]), x_way[t]});  // its data still in the buffer
        if (ok) begin gr_go = 1'b1; gr_t = TW'(t); end
      end
    end
    // the data read port: a victim's read into the writeback buffer goes
    // before a Grant
    for (int k = NT - 1; k >= 0; k--) begin
      t = (int'(mm_rr) + k) % NT;
      if (x_st[t] == S_VWB && !wb_v && !wb_ld && !(q_v && q_a == {set_of(x_line[t]), x_way[t]}))
        begin vr_go = 1'b1; vr_t = TW'(t); end
    end
    if (vr_go) gr_go = 1'b0;
    for (int k = NT - 1; k >= 0; k--) begin
      t = (int'(mm_rr) + k) % NT;
      if ((x_st[t] == S_VWB && wb_v && wb_slot == TW'(t)) || x_st[t] == S_FREQ) begin mm_go = 1'b1; mm_t = TW'(t); end
    end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      dd_new <= '0; id_new <= '0; wb_v <= 1'b0; wb_ld <= 1'b0; wb_slot <= '0;
    end else begin
      for (int h = 0; h < N; h++) begin
        dd_new[h] <= gr_go && !x_ic[gr_t] && int'(x_h[gr_t]) == h;
        id_new[h] <= gr_go &&  x_ic[gr_t] && int'(x_h[gr_t]) == h;
      end
      wb_ld <= vr_go;
      if (vr_go) wb_slot <= vr_t;
      if (wb_ld) wb_v <= 1'b1;
      if (mm_go && dn_rsp.gnt && x_st[mm_t] == S_VWB) wb_v <= 1'b0;
    end
  end
  always_ff @(posedge clk) begin
    for (int h = 0; h < N; h++) begin
      if (dd_new[h]) dd_dat[h] <= dr_q;
      if (id_new[h]) id_dat[h] <= dr_q;
    end
    if (wb_ld) wb_d <= dr_q;
  end

  // ---------------------------------------------------------------- memory port
  always_comb begin
    dn_req = '0;
    if (mm_go) begin
      dn_req.valid = 1'b1;
      dn_req.id    = MID_W'(mm_t);
      if (x_st[mm_t] == S_VWB) begin
        dn_req.we    = 1'b1;
        dn_req.addr  = {x_vl[mm_t], 6'd0};
        dn_req.wdata = wb_d;
      end else
        dn_req.addr = {x_line[mm_t], 6'd0};
    end
  end

  // ---------------------------------------------------------------- request fields
  // (written once, at allocation; a free slot's fields are never read, so no
  // reset — kept apart from the main block: Verilator 5.028 dropped these
  // indexed writes there, next to the reset loop, in some configurations)
  always_ff @(posedge clk)
    if (rst_n && a_go) begin
      x_op[t_free] <= a_req.op; x_ic[t_free] <= !a_pick[0]; x_h[t_free] <= NHW'(int'(a_pick) / 2);
      x_src[t_free] <= a_req.source; x_line[t_free] <= a_req.line;
    end

  // ---------------------------------------------------------------- next state
  // The small state (slots, probe queues, D outputs) is computed here with
  // blocking writes and registered as whole arrays below; the directory
  // arrays get explicit write requests (one per source and cycle) applied by
  // plain indexed writes.  (Verilator 5.028 mis-scheduled indexed / looped
  // non-blocking writes to these arrays from several places of one block:
  // lost Grants, lost request fields.)
  st_e          xs_n   [NT];
  line_t        xvl_n  [NT];
  logic         xva_n  [NT];
  logic [WW-1:0] xw_n  [NT];
  logic         xwr_n  [NT];
  logic [N-1:0] xp_n   [NT];
  logic         xt_n   [NT];
  line_t        xpl_n  [NT];
  logic [TAGW-1:0] xr_n [NT][WAYS];
  coh_b_t       bq_x   [N][BQ];
  logic [BQW:0] bqn_x  [N];
  coh_d_t       dd_x   [N];
  coh_d_t       id_x   [N];
  logic         ra_x   [N];
  logic [SRC_W-1:0] ras_x [N];
  logic [NSW-1:0] a_rr_n;
  logic [NHW-1:0] c_rr_n;
  logic [TW-1:0]  pi_rr_n, gr_rr_n, mm_rr_n, lk_rr_n;
  // directory write requests
  logic          cw_v;  logic [IW-1:0] cw_s; logic [WW-1:0] cw_w;     // C: data / dirty / sharers / owner
  logic          cw_dat; logic [511:0] cw_d; logic [N-1:0] cw_shr; logic cw_ov;
  logic          gw_v;  logic [IW-1:0] gw_s; logic [WW-1:0] gw_w;     // grant: sharers / owner, rotation
  logic [N-1:0]  gw_shr; logic gw_ov; logic [NHW-1:0] gw_own; logic gw_rr;
  logic          fw_v;  logic [IW-1:0] fw_s; logic [WW-1:0] fw_w;     // refill: install the line
  line_t         fw_l;  logic [511:0] fw_d;
  logic          mw_v;  logic [IW-1:0] mw_s; logic [WW-1:0] mw_w;     // memory grant: victim gone

  always_comb begin
    logic          vic_used;
    logic [IW-1:0] s;
    logic [WW-1:0] w;
    logic [N-1:0]  pm;
    logic          f, to_n;
    int            t, i;
    logic [BQW:0]  n;
    coh_d_t        d;
    coh_c_t        c;
    vic_used = 1'b0; s = '0; w = '0; pm = '0; f = 1'b0; to_n = 1'b0; t = 0; i = 0; n = '0; d = '0; c = '0;
    xs_n = x_st; xvl_n = x_vl; xva_n = x_vact; xw_n = x_way; xwr_n = x_wres; xp_n = x_pend; xt_n = x_ton; xpl_n = x_pl;
    for (int k = 0; k < NT; k++) for (int j = 0; j < WAYS; j++) xr_n[k][j] = row_tag(k, j);   // rows read last cycle
    bq_x = bq; bqn_x = bq_n; dd_x = dd_q; id_x = id_q; ra_x = ra_v; ras_x = ra_src;
    a_rr_n = a_rr; c_rr_n = c_rr; pi_rr_n = pi_rr; gr_rr_n = gr_rr; mm_rr_n = mm_rr; lk_rr_n = lk_rr;
    cw_v = 1'b0; cw_s = '0; cw_w = '0; cw_dat = 1'b0; cw_d = '0; cw_shr = '0; cw_ov = 1'b0;
    gw_v = 1'b0; gw_s = '0; gw_w = '0; gw_shr = '0; gw_ov = 1'b0; gw_own = '0; gw_rr = 1'b0;
    fw_v = 1'b0; fw_s = '0; fw_w = '0; fw_l = '0; fw_d = '0;
    mw_v = 1'b0; mw_s = '0; mw_w = '0;

    // ---- outputs leave
    for (int h = 0; h < N; h++) begin
      if (dd_q[h].valid && dc_d_rdy[h]) dd_x[h] = '0;
      if (id_q[h].valid && ic_d_rdy[h]) id_x[h] = '0;
    end
    // ---- probe queues: pop the head, push the issuing slot's probes
    for (int h = 0; h < N; h++) begin
      n = bq_n[h];
      if (bq_n[h] != 0 && dc_b_rdy[h]) begin
        for (int k = 0; k < BQ - 1; k++) bq_x[h][k] = bq[h][k + 1];
        bq_x[h][BQ-1] = '0;
        n = n - 1'b1;
      end
      if (pi_go && x_pend[pi_t][h]) begin
        bq_x[h][n[BQW-1:0]] = '{valid: 1'b1, to_n: x_ton[pi_t], line: x_pl[pi_t]};
        n = n + 1'b1;
      end
      bqn_x[h] = n;
    end
    // ---- ReleaseAck: goes out when the D slot is free (before a Grant)
    for (int h = 0; h < N; h++)
      if (ra_v[h] && (!dd_q[h].valid || dc_d_rdy[h])) begin
        dd_x[h] = '{valid: 1'b1, op: D_RELACK, to_t: 1'b0, source: ra_src[h], sink: '0, data: '0};
        ra_x[h] = 1'b0;
      end

    // ---- C channel, stage 2 (accepted last cycle, tags read then)
    if (c2_v) begin
      c = c2;
      if (c2_hit(w)) begin
        s = set_of(c.line);
        cw_v = 1'b1; cw_s = s; cw_w = w;
        cw_dat = c.op inside {C_PACKD, C_RELD}; cw_d = c.data;
        cw_shr = l_shr[s][w]; cw_ov = l_ov[s][w];
        unique case (c.param)
          SH_TTOB:                   begin cw_shr = cw_shr | (N'(1) << c2_h);  if (l_ov[s][w] && l_own[s][w] == c2_h) cw_ov = 1'b0; end
          SH_TTON, SH_BTON, SH_NTON: begin cw_shr = cw_shr & ~(N'(1) << c2_h); if (l_ov[s][w] && l_own[s][w] == c2_h) cw_ov = 1'b0; end
          default: ;
        endcase
      end
      if (c.op inside {C_PACK, C_PACKD}) begin
        for (int k = 0; k < NT; k++)
          if ((x_st[k] == S_PROBE || x_st[k] == S_VPROBE) && x_pl[k] == c.line) xp_n[k] = x_pend[k] & ~(N'(1) << c2_h);
      end else begin ra_x[c2_h] = 1'b1; ras_x[c2_h] = c.source; end
    end
    if (c_go) c_rr_n = NHW'((int'(c_h) + 1) % N);

    // ---- E: GrantAck frees its slot
    for (int h = 0; h < N; h++)
      if (dc_e[h].valid && x_st[dc_e[h].sink[TW-1:0]] == S_WAITE) begin
        xs_n[dc_e[h].sink[TW-1:0]]  = S_FREE;
        xwr_n[dc_e[h].sink[TW-1:0]] = 1'b0;
      end

    // ---- new transaction
    if (a_go) begin
      xs_n[t_free] = S_LOOK; xva_n[t_free] = 1'b0; xwr_n[t_free] = 1'b0; xp_n[t_free] = '0;
      a_rr_n = NSW'((int'(a_pick) + 1) % NS);
    end

    // ---- memory port
    if (mm_go && dn_rsp.gnt) begin
      xs_n[mm_t] = (x_st[mm_t] == S_VWB) ? S_FREQ : S_FWAIT;
      mw_v = 1'b1; mw_s = set_of(x_line[mm_t]); mw_w = x_way[mm_t];     // the victim is gone
      xva_n[mm_t] = 1'b0;
      mm_rr_n = TW'((int'(mm_t) + 1) % NT);
    end
    if (dn_rsp.rvalid) begin
      t = int'(dn_rsp.rid[TW-1:0]);
      fw_v = 1'b1; fw_s = set_of(x_line[t]); fw_w = x_way[t]; fw_l = x_line[t]; fw_d = dn_rsp.rdata;
      xs_n[t] = S_DECIDE;
      for (int k = 0; k < NT; k++) if (set_of(x_line[k]) == fw_s) xr_n[k][fw_w] = tag_of(fw_l);
    end

    // ---- probe issue
    if (pi_go) begin
      xs_n[pi_t] = (x_st[pi_t] == S_VISS) ? S_VPROBE : S_PROBE;
      pi_rr_n = TW'((int'(pi_t) + 1) % NT);
    end

    // ---- grant
    if (gr_go) begin
      s = set_of(x_line[gr_t]); w = x_way[gr_t];
      if (x_ic[gr_t]) begin
        id_x[x_h[gr_t]] = '{valid: 1'b1, op: D_ACCD, to_t: 1'b0, source: x_src[gr_t], sink: '0, data: '0};   // (data: the SRAM, see g_out)
        xs_n[gr_t] = S_FREE; xwr_n[gr_t] = 1'b0;
      end else begin
        d = '{valid: 1'b1, op: D_GRANTD, to_t: 1'b1, source: x_src[gr_t], sink: SINK_W'(gr_t), data: '0};
        gw_v = 1'b1; gw_s = s; gw_w = w; gw_shr = l_shr[s][w]; gw_ov = l_ov[s][w]; gw_own = l_own[s][w]; gw_rr = 1'b1;
        unique case (x_op[gr_t])
          A_NTOB: if (l_ov[s][w] || l_shr[s][w] != '0) begin
                    d.to_t = 1'b0; gw_shr = l_shr[s][w] | (N'(1) << x_h[gr_t]);
                  end else begin
                    gw_ov = 1'b1; gw_own = x_h[gr_t];                      // nobody else: E
                  end
          A_NTOT, A_BTOT: begin
                    if (x_op[gr_t] == A_BTOT && l_shr[s][w][x_h[gr_t]]) d.op = D_GRANT;
                    gw_shr = '0; gw_ov = 1'b1; gw_own = x_h[gr_t];
                  end
          default: ;
        endcase
        dd_x[x_h[gr_t]] = d;
        xs_n[gr_t] = S_WAITE;
      end
      gr_rr_n = TW'((int'(gr_t) + 1) % NT);
    end

    // ---- per-slot steps.  Every lookup that hits proceeds; only one slot
    // per cycle may pick a victim (two could take the same way), in
    // round-robin order.
    for (int k = 0; k < NT; k++) begin
      t = (int'(lk_rr) + k) % NT;
      s = set_of(x_line[t]);
      unique case (x_st[t])
        S_LOOK: begin
          if (hit_of(t, w)) begin
            // a hit on a way another slot took as its victim (accepted in the
            // cycle it was chosen): wait until the victim is gone, then miss
            if (!way_res(s, w)) begin xw_n[t] = w; xwr_n[t] = 1'b1; xs_n[t] = S_DECIDE; end
          end else if (!vic_used) begin
            vic_used = 1'b1;
            lk_rr_n = TW'((t + 1) % NT);
            f = 1'b0; w = '0;
            for (int j = 0; j < WAYS; j++)
              if (!f && !l_v[s][j] && !way_res(s, WW'(j))) begin f = 1'b1; w = WW'(j); end
            for (int r = 0; r < WAYS; r++) begin
              i = 0;
              for (int j = 0; j < WAYS; j++) if (l_rr[s][j]) i = (j + r) % WAYS;
              if (!f && !way_res(s, WW'(i)) && !line_busy({row_tag(t, i), s})) begin f = 1'b1; w = WW'(i); end
            end
            if (f) begin
              xw_n[t] = w; xwr_n[t] = 1'b1;
              if (!l_v[s][w]) xs_n[t] = S_FREQ;
              else begin
                pm = l_shr[s][w];
                if (l_ov[s][w]) pm[l_own[s][w]] = 1'b1;
                xvl_n[t] = {row_tag(t, int'(w)), s}; xva_n[t] = 1'b1;
                xpl_n[t] = {row_tag(t, int'(w)), s}; xt_n[t] = 1'b1; xp_n[t] = pm;
                xs_n[t] = (pm == '0) ? (l_dirty[s][w] ? S_VWB : S_FREQ) : S_VISS;
              end
            end
          end
        end
        S_VPROBE: if (x_pend[t] == '0) xs_n[t] = l_dirty[s][x_way[t]] ? S_VWB : S_FREQ;
        S_DECIDE: begin
          pm = '0;
          to_n = !(x_ic[t] || x_op[t] == A_NTOB);
          if (!to_n) begin
            if (l_ov[s][x_way[t]]) pm[l_own[s][x_way[t]]] = 1'b1;
          end else begin
            pm = l_shr[s][x_way[t]];
            if (l_ov[s][x_way[t]]) pm[l_own[s][x_way[t]]] = 1'b1;
            pm[x_h[t]] = 1'b0;
          end
          xpl_n[t] = x_line[t]; xt_n[t] = to_n; xp_n[t] = pm;
          xs_n[t] = (pm == '0) ? S_GRANT : S_PISS;
        end
        S_PROBE: if (x_pend[t] == '0) xs_n[t] = S_GRANT;
        default: ;
      endcase
    end
  end

  // data and tag array ports
  always_comb begin
    dr_re = vr_go || gr_go;
    dr_a  = vr_go ? {set_of(x_line[vr_t]), x_way[vr_t]} : {set_of(x_line[gr_t]), x_way[gr_t]};
    // write: refill, then the buffered C data, then stage-2 C data
    dw_we = fw_v || q_v || (cw_v && cw_dat);
    dw_a  = fw_v ? {fw_s, fw_w} : q_v ? q_a : {cw_s, cw_w};
    dw_d  = fw_v ? fw_d : q_v ? q_d : cw_d;
    tr_re = c_go || a_go;
    tr_a  = c_go ? set_of(dc_c[c_h].line) : set_of(a_req.line);
    tw_we = fw_v;
    tw_a  = fw_s;
    tw_d  = {WAYS{tag_of(fw_l)}};
    tw_m  = WAYS'(1) << fw_w;
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      c2_v <= 1'b0; q_v <= 1'b0; lf_v <= 1'b0;
      for (int t = 0; t < NT; t++) x_rnew[t] <= 1'b0;
    end else begin
      c2_v <= c_go;
      lf_v <= fw_v;
      if (q_v && !fw_v) q_v <= 1'b0;                               // written
      if (cw_v && cw_dat && (fw_v || q_v)) q_v <= 1'b1;            // the port is taken: wait
      for (int t = 0; t < NT; t++) x_rnew[t] <= a_go && TW'(t) == t_free;
    end
  end
  always_ff @(posedge clk) begin
    if (c_go) begin c2 <= dc_c[c_h]; c2_h <= c_h; end
    lf_s <= fw_s; lf_w <= fw_w; lf_tag <= tag_of(fw_l);
    if (cw_v && cw_dat && (fw_v || q_v)) begin q_a <= {cw_s, cw_w}; q_d <= cw_d; end
    x_row <= xr_n;
  end

  // ---------------------------------------------------------------- small state
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int t = 0; t < NT; t++) begin
        x_st[t] <= S_FREE; x_vl[t] <= '0; x_vact[t] <= 1'b0; x_way[t] <= '0; x_wres[t] <= 1'b0;
        x_pend[t] <= '0; x_ton[t] <= 1'b0; x_pl[t] <= '0;
      end
      for (int h = 0; h < N; h++) begin
        bq_n[h] <= '0; dd_q[h] <= '0; id_q[h] <= '0; ra_v[h] <= 1'b0; ra_src[h] <= '0;
        for (int k = 0; k < BQ; k++) bq[h][k] <= '0;
      end
      a_rr <= '0; c_rr <= '0; pi_rr <= '0; gr_rr <= '0; mm_rr <= '0; lk_rr <= '0;
    end else begin
      x_st <= xs_n; x_vl <= xvl_n; x_vact <= xva_n; x_way <= xw_n; x_wres <= xwr_n;
      x_pend <= xp_n; x_ton <= xt_n; x_pl <= xpl_n;
      bq <= bq_x; bq_n <= bqn_x; dd_q <= dd_x; id_q <= id_x; ra_v <= ra_x; ra_src <= ras_x;
      a_rr <= a_rr_n; c_rr <= c_rr_n; pi_rr <= pi_rr_n; gr_rr <= gr_rr_n; mm_rr <= mm_rr_n; lk_rr <= lk_rr_n;
    end
  end

  // ---------------------------------------------------------------- directory
  // (the sources never write the same element in one cycle: one transaction
  // per line, reserved ways, a Grant waits for a same-line C message)
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int st = 0; st < SETS; st++) begin
        l_rr[st] <= WAYS'(1);
        for (int ww = 0; ww < WAYS; ww++) begin l_v[st][ww] <= 1'b0; l_shr[st][ww] <= '0; l_ov[st][ww] <= 1'b0; end
      end
    end else begin
      if (cw_v) begin
        if (cw_dat) l_dirty[cw_s][cw_w] <= 1'b1;
        l_shr[cw_s][cw_w] <= cw_shr; l_ov[cw_s][cw_w] <= cw_ov;
      end
      if (gw_v) begin
        l_shr[gw_s][gw_w] <= gw_shr; l_ov[gw_s][gw_w] <= gw_ov; l_own[gw_s][gw_w] <= gw_own;
        if (gw_rr) l_rr[gw_s] <= {l_rr[gw_s][WAYS-2:0], l_rr[gw_s][WAYS-1]};
      end
      if (mw_v) l_v[mw_s][mw_w] <= 1'b0;
      if (fw_v) begin
        l_v[fw_s][fw_w] <= 1'b1;
        l_dirty[fw_s][fw_w] <= 1'b0; l_shr[fw_s][fw_w] <= '0; l_ov[fw_s][fw_w] <= 1'b0;
      end
    end
  end

`ifdef KZ_L2C_TRACE
  logic dbg_d00;
  longint unsigned tr_cyc;
  always_ff @(posedge clk) tr_cyc <= rst_n ? tr_cyc + 1 : 0;
  logic [N-1:0] tr_av;
  always_ff @(posedge clk) for (int h = 0; h < N; h++) tr_av[h] <= dc_a[h].valid;
  always_ff @(posedge clk) dbg_d00 <= l_dirty[0][0];
  always_ff @(posedge clk) if (rst_n) begin
    if (SETS == 2 && l_dirty[0][0] != dbg_d00) $display("%0d   DIRTY[0][0] %0d -> %0d (tag line %h, v=%0d)", tr_cyc, dbg_d00, l_dirty[0][0], 1'b0, l_v[0][0]);
    if (c_go) $display("%0d C h%0d op=%0d param=%0d line=%h data=%h", tr_cyc, c_h, dc_c[c_h].op, dc_c[c_h].param, dc_c[c_h].line, dc_c[c_h].data[63:0]);
    if (a_go) $display("%0d A pick=%0d op=%0d line=%h slot=%0d", tr_cyc, a_pick, a_req.op, a_req.line, t_free);
    if (mm_go && dn_rsp.gnt) $display("%0d MEM slot=%0d we=%0d line=%h st=%0d way=%0d xline=%h", tr_cyc, mm_t, dn_req.we, dn_req.addr[55:6], x_st[mm_t], x_way[mm_t], x_line[mm_t]);
    if (gr_go) $display("%0d GRANT slot=%0d h%0d ic=%0d op=%0d line=%h way=%0d ov=%0d own=%0d shr=%b", tr_cyc, gr_t, x_h[gr_t], x_ic[gr_t], x_op[gr_t], x_line[gr_t], x_way[gr_t],
                        l_ov[set_of(x_line[gr_t])][x_way[gr_t]], l_own[set_of(x_line[gr_t])][x_way[gr_t]], l_shr[set_of(x_line[gr_t])][x_way[gr_t]]);
    if (dn_rsp.rvalid) $display("%0d FILL slot=%0d line=%h way=%0d", tr_cyc, dn_rsp.rid[TW-1:0], x_line[dn_rsp.rid[TW-1:0]], x_way[dn_rsp.rid[TW-1:0]]);
    for (int h = 0; h < N; h++) begin
      if (dc_b[h].valid && dc_b_rdy[h]) $display("%0d B h%0d toN=%0d line=%h", tr_cyc, h, dc_b[h].to_n, dc_b[h].line);
      if (dc_a[h].valid && !tr_av[h]) $display("%0d AREQ h%0d op=%0d line=%h", tr_cyc, h, dc_a[h].op, dc_a[h].line);
      if (dc_e[h].valid && dc_e_rdy[h]) $display("%0d E h%0d sink=%0d", tr_cyc, h, dc_e[h].sink);
      if (dd_q[h].valid && dc_d_rdy[h]) $display("%0d D h%0d op=%0d toT=%0d sink=%0d", tr_cyc, h, dd_q[h].op, dd_q[h].to_t, dd_q[h].sink);
    end
  end
`endif
`ifdef KZ_ASSERT
  // a behavioural copy of the tags, for the checks below only
  logic [TAGW-1:0] sh_tag [SETS][WAYS];
  always_ff @(posedge clk) if (rst_n && fw_v) sh_tag[fw_s][fw_w] <= tag_of(fw_l);
  function automatic logic sh_hit(input line_t l, output logic [WW-1:0] w);
    sh_hit = 1'b0; w = '0;
    for (int i = 0; i < WAYS; i++)
      if (l_v[set_of(l)][i] && sh_tag[set_of(l)][i] == tag_of(l)) begin sh_hit = 1'b1; w = WW'(i); end
  endfunction
  logic  dchk_v;
  line_t dchk_l;
  always_ff @(posedge clk) begin
    dchk_v <= rst_n && c2_v && c2.op inside {C_PACKD, C_RELD};
    dchk_l <= c2.line;
  end
  // directory invariants (the model's SWMR, seen from the L2) and slot sanity
  always_ff @(posedge clk) if (rst_n) begin
    for (int s = 0; s < SETS; s++)
      for (int w = 0; w < WAYS; w++) begin
        assert (!(l_v[s][w] && l_ov[s][w] && l_shr[s][w] != '0))
          else $error("l2c: set %0d way %0d has an owner and sharers", s, w);
        assert (l_v[s][w] || (l_shr[s][w] == '0 && !l_ov[s][w]))
          else $error("l2c: invalid line with L1 copies (inclusion)");
      end
    for (int t = 0; t < NT; t++)
      for (int u = t + 1; u < NT; u++)
        assert (x_st[t] == S_FREE || x_st[u] == S_FREE || x_line[t] != x_line[u])
          else $error("l2c: slots %0d and %0d on the same line", t, u);
    if (c2_v) begin
      logic [WW-1:0] w, w2;
      assert (sh_hit(c2.line, w)) else $error("l2c: C message for a line not in the L2 (inclusion)");
      assert (!sh_hit(c2.line, w) || (c2_hit(w2) && w2 == w)) else $error("l2c: C stage 2 found the wrong way (line %h)", c2.line);
    end
    for (int t = 0; t < NT; t++)
      if (x_st[t] == S_LOOK)
        for (int i = 0; i < WAYS; i++)
          assert (row_tag(t, i) == sh_tag[set_of(x_line[t])][i] || !l_v[set_of(x_line[t])][i])
            else $error("l2c: slot %0d has a stale tag of way %0d", t, i);
    if (dchk_v) begin
      logic [WW-1:0] w;
      if (sh_hit(dchk_l, w))
        assert (l_dirty[set_of(dchk_l)][w]) else $error("l2c: dirty bit lost after a data C message (line %h)", dchk_l);
    end
    for (int st = 0; st < SETS; st++)
      for (int w = 0; w < WAYS; w++)
        for (int u = w + 1; u < WAYS; u++)
          assert (!(l_v[st][w] && l_v[st][u] && sh_tag[st][w] == sh_tag[st][u]))
            else $error("l2c: set %0d holds a line twice (ways %0d, %0d)", st, w, u);
    if (dn_rsp.rvalid) begin
      logic [WW-1:0] w;
      assert (!sh_hit(x_line[dn_rsp.rid[TW-1:0]], w))
        else $error("l2c: refill of a line already present (slot %0d)", dn_rsp.rid[TW-1:0]);
    end
  end
`endif
endmodule
