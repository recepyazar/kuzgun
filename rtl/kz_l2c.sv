// ============================================================================
// Coherent L2 (LLC + directory), multicore M3 — version 1.
//   * inclusive: every line in an L1 D$ is also here; each line keeps a
//     precise directory: sharers (B copies) and an owner (T copy, E or M)
//   * MESI in the L1s, TileLink-C style channels A..E (kz_pkg coh_*_t,
//     plans/tr/coherence_spec.md); the protocol is the one proven in
//     formal/coherence (coh_model.sv: same transaction order)
//   * version 1 is deliberately simple: ONE transaction at a time (the
//     model's "one active transaction per line", applied to the whole L2),
//     behavioural arrays; concurrency across lines and SRAM arrays come next
//   * the C channel (ProbeAck, Release) is accepted in every state: a
//     transaction may wait on C, never the other way round (priority
//     E > D > C > B > A)
// Transaction: A request -> lookup -> [victim: back-invalidate its L1
// copies (Probe toN), write it back if dirty] -> [miss: DRAM read] ->
// [Probe owner / sharers] -> Grant / AccessAckData -> [GrantAck] -> idle.
// ============================================================================
module kz_l2c
  import kz_pkg::*;
#(
  parameter int N    = NUM_HARTS,
  parameter int SETS = 64,
  parameter int WAYS = 4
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
  typedef logic [49:0] line_t;

  // ---------------------------------------------------------------- arrays
  logic            l_v     [SETS][WAYS];
  logic [TAGW-1:0] l_tag   [SETS][WAYS];
  logic            l_dirty [SETS][WAYS];           // differs from memory
  logic [N-1:0]    l_shr   [SETS][WAYS];           // L1s with a B copy
  logic            l_ov    [SETS][WAYS];           // an L1 has T
  logic [NHW-1:0]  l_own   [SETS][WAYS];
  logic [511:0]    l_data  [SETS][WAYS];
  logic [WAYS-1:0] l_rr    [SETS];                 // victim pointer (one-hot rotation)

  function automatic logic [IW-1:0]   set_of(input line_t l); return l[IW-1:0]; endfunction
  function automatic logic [TAGW-1:0] tag_of(input line_t l); return l[49 -: TAGW]; endfunction

  // ---------------------------------------------------------------- transaction
  typedef enum logic [3:0] { S_IDLE, S_LOOK, S_VPROBE, S_VWB, S_FREQ, S_FWAIT, S_DECIDE,
                             S_PROBE, S_GRANT, S_WAITE } st_e;
  st_e              x_st;
  a_op_e            x_op;
  logic             x_ic;                          // request from an I$ (Get)
  logic [NHW-1:0]   x_h;                           // requesting hart
  logic [SRC_W-1:0] x_src;
  line_t            x_line;
  logic [WW-1:0]    x_way;
  logic [N-1:0]     x_pend;                        // probe acks still expected
  logic [NSW-1:0]   a_rr;

  // per-hart output registers
  coh_b_t           b_q   [N];
  coh_d_t           dd_q  [N];                     // D to the D$
  coh_d_t           id_q  [N];                     // D to the I$
  logic             ra_v  [N];                     // ReleaseAck owed
  logic [SRC_W-1:0] ra_src[N];
  logic [NHW-1:0]   c_rr;

  for (genvar h = 0; h < N; h++) begin : g_out
    assign dc_b[h] = b_q[h];
    assign dc_d[h] = dd_q[h];
    assign ic_d[h] = id_q[h];
  end

  // lookup of a line (behavioural: all ways at once)
  function automatic logic hit_of(input line_t l, output logic [WW-1:0] w);
    hit_of = 1'b0; w = '0;
    for (int i = 0; i < WAYS; i++)
      if (l_v[set_of(l)][i] && l_tag[set_of(l)][i] == tag_of(l)) begin hit_of = 1'b1; w = WW'(i); end
  endfunction

  // ---------------------------------------------------------------- A arbiter (idle only)
  logic           a_go;
  logic [NSW-1:0] a_pick;
  coh_a_t         a_req;
  always_comb begin
    a_go = 1'b0; a_pick = '0; a_req = '0;
    if (x_st == S_IDLE)
      for (int k = NS - 1; k >= 0; k--) begin
        int s;
        s = (int'(a_rr) + k) % NS;
        if ((s % 2 == 0) ? ic_a[s / 2].valid : dc_a[s / 2].valid) begin a_go = 1'b1; a_pick = NSW'(s); end
      end
    a_req = a_pick[0] ? dc_a[a_pick / 2] : ic_a[a_pick / 2];
    for (int h = 0; h < N; h++) begin
      ic_a_rdy[h] = a_go && int'(a_pick) == 2 * h;
      dc_a_rdy[h] = a_go && int'(a_pick) == 2 * h + 1;
    end
  end

  // ---------------------------------------------------------------- C arbiter (always)
  // a Release needs the hart's ReleaseAck slot free; ProbeAcks always go
  logic           c_go;
  logic [NHW-1:0] c_h;
  always_comb begin
    c_go = 1'b0; c_h = '0;
    for (int k = N - 1; k >= 0; k--) begin
      int h;
      h = (int'(c_rr) + k) % N;
      if (dc_c[h].valid && (dc_c[h].op inside {C_PACK, C_PACKD} || !ra_v[h])) begin c_go = 1'b1; c_h = NHW'(h); end
    end
    for (int h = 0; h < N; h++) dc_c_rdy[h] = c_go && int'(c_h) == h;
  end

  // E: only the GrantAck of the current transaction
  always_comb for (int h = 0; h < N; h++) dc_e_rdy[h] = (x_st == S_WAITE) && int'(x_h) == h;

  // ---------------------------------------------------------------- memory port
  always_comb begin
    dn_req = '0;
    if (x_st == S_VWB) begin
      dn_req.valid = 1'b1; dn_req.we = 1'b1;
      dn_req.addr  = {l_tag[set_of(x_line)][x_way], set_of(x_line), 6'd0};
      dn_req.wdata = l_data[set_of(x_line)][x_way];
    end else if (x_st == S_FREQ) begin
      dn_req.valid = 1'b1; dn_req.addr = {x_line, 6'd0};
    end
  end

  // ---------------------------------------------------------------- state
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      x_st <= S_IDLE; x_op <= A_NTOB; x_ic <= 1'b0; x_h <= '0; x_src <= '0; x_line <= '0;
      x_way <= '0; x_pend <= '0; a_rr <= '0; c_rr <= '0;
      for (int h = 0; h < N; h++) begin b_q[h] <= '0; dd_q[h] <= '0; id_q[h] <= '0; ra_v[h] <= 1'b0; ra_src[h] <= '0; end
      for (int s = 0; s < SETS; s++) begin
        l_rr[s] <= WAYS'(1);
        for (int w = 0; w < WAYS; w++) begin
          l_v[s][w] <= 1'b0; l_dirty[s][w] <= 1'b0; l_shr[s][w] <= '0; l_ov[s][w] <= 1'b0; l_own[s][w] <= '0;
        end
      end
    end else begin
      // ---- outputs leave
      for (int h = 0; h < N; h++) begin
        if (b_q[h].valid && dc_b_rdy[h])  b_q[h].valid  <= 1'b0;
        if (dd_q[h].valid && dc_d_rdy[h]) dd_q[h].valid <= 1'b0;
        if (id_q[h].valid && ic_d_rdy[h]) id_q[h].valid <= 1'b0;
      end
      // ---- ReleaseAck: goes out when the D slot is free (before a Grant)
      for (int h = 0; h < N; h++)
        if (ra_v[h] && (!dd_q[h].valid || dc_d_rdy[h])) begin
          dd_q[h] <= '{valid: 1'b1, op: D_RELACK, to_t: 1'b0, source: ra_src[h], sink: '0, data: '0};
          ra_v[h] <= 1'b0;
        end

      // ---- C channel: ProbeAck(Data) / Release(Data), from hart c_h
      if (c_go) begin
        coh_c_t        c;
        logic [WW-1:0] w;
        logic          hit;
        c = dc_c[c_h];
        hit = hit_of(c.line, w);
        if (hit) begin
          if (c.op inside {C_PACKD, C_RELD}) begin
            l_data[set_of(c.line)][w]  <= c.data;
            l_dirty[set_of(c.line)][w] <= 1'b1;
          end
          // (whole-element updates: Verilator 5.028 mis-schedules bit
          // writes into array elements)
          unique case (c.param)
            SH_TTOB: begin
              l_shr[set_of(c.line)][w] <= l_shr[set_of(c.line)][w] | (N'(1) << c_h);
              if (l_ov[set_of(c.line)][w] && l_own[set_of(c.line)][w] == c_h) l_ov[set_of(c.line)][w] <= 1'b0;
            end
            SH_TTON, SH_BTON, SH_NTON: begin
              l_shr[set_of(c.line)][w] <= l_shr[set_of(c.line)][w] & ~(N'(1) << c_h);
              if (l_ov[set_of(c.line)][w] && l_own[set_of(c.line)][w] == c_h) l_ov[set_of(c.line)][w] <= 1'b0;
            end
            default: ;                                 // TtoT / BtoB: no change
          endcase
        end
        if (c.op inside {C_PACK, C_PACKD}) x_pend[c_h] <= 1'b0;
        else begin ra_v[c_h] <= 1'b1; ra_src[c_h] <= c.source; end
        c_rr <= NHW'((int'(c_h) + 1) % N);
      end

      // ---- the transaction
      unique case (x_st)
        S_IDLE: if (a_go) begin
          x_op <= a_req.op; x_ic <= !a_pick[0]; x_h <= NHW'(int'(a_pick) / 2);
          x_src <= a_req.source; x_line <= a_req.line;
          a_rr <= NSW'((int'(a_pick) + 1) % NS);
          x_st <= S_LOOK;
        end
        S_LOOK: begin
          logic [WW-1:0] w;
          logic [IW-1:0] s;
          s = set_of(x_line);
          if (hit_of(x_line, w)) begin
            x_way <= w; x_st <= S_DECIDE;
          end else begin
            // victim: a free way, else the next one in rotation
            logic found;
            found = 1'b0; w = '0;
            for (int i = 0; i < WAYS; i++) if (!found && !l_v[s][i]) begin found = 1'b1; w = WW'(i); end
            if (!found) for (int i = 0; i < WAYS; i++) if (l_rr[s][i]) w = WW'(i);
            x_way <= w;
            if (!l_v[s][w]) x_st <= S_FREQ;
            else begin
              logic [N-1:0] pm;
              pm = l_shr[s][w];
              if (l_ov[s][w]) pm[l_own[s][w]] = 1'b1;
              for (int h = 0; h < N; h++)
                if (pm[h]) b_q[h] <= '{valid: 1'b1, to_n: 1'b1, line: {l_tag[s][w], s}};
              x_pend <= pm;
              x_st <= S_VPROBE;
            end
          end
        end
        S_VPROBE: if (x_pend == '0)                     // every copy of the victim is gone
          x_st <= l_dirty[set_of(x_line)][x_way] ? S_VWB : S_FREQ;
        S_VWB: if (dn_rsp.gnt) begin
          l_v[set_of(x_line)][x_way] <= 1'b0;
          x_st <= S_FREQ;
        end
        S_FREQ: if (dn_rsp.gnt) begin
          l_v[set_of(x_line)][x_way] <= 1'b0;
          x_st <= S_FWAIT;
        end
        S_FWAIT: if (dn_rsp.rvalid) begin
          l_v[set_of(x_line)][x_way]     <= 1'b1;
          l_tag[set_of(x_line)][x_way]   <= tag_of(x_line);
          l_data[set_of(x_line)][x_way]  <= dn_rsp.rdata;
          l_dirty[set_of(x_line)][x_way] <= 1'b0;
          l_shr[set_of(x_line)][x_way]   <= '0;
          l_ov[set_of(x_line)][x_way]    <= 1'b0;
          x_st <= S_DECIDE;
        end
        S_DECIDE: begin
          // probes the request needs: Get / NtoB downgrade an owner (toB);
          // NtoT / BtoT invalidate every other copy (toN)
          logic [IW-1:0] s;
          logic [N-1:0]  pm;
          logic          to_n;
          s = set_of(x_line);
          pm = '0;
          to_n = !(x_ic || x_op == A_NTOB);
          if (!to_n) begin
            if (l_ov[s][x_way]) pm[l_own[s][x_way]] = 1'b1;
          end else begin
            pm = l_shr[s][x_way];
            if (l_ov[s][x_way]) pm[l_own[s][x_way]] = 1'b1;
            pm[x_h] = 1'b0;
          end
          for (int h = 0; h < N; h++)
            if (pm[h]) b_q[h] <= '{valid: 1'b1, to_n: to_n, line: x_line};
          x_pend <= pm;
          x_st <= (pm == '0) ? S_GRANT : S_PROBE;
        end
        S_PROBE: if (x_pend == '0) x_st <= S_GRANT;
        S_GRANT: begin
          logic [IW-1:0] s;
          s = set_of(x_line);
          if (x_ic) begin
            if (!id_q[x_h].valid || ic_d_rdy[x_h]) begin
              id_q[x_h] <= '{valid: 1'b1, op: D_ACCD, to_t: 1'b0, source: x_src, sink: '0, data: l_data[s][x_way]};
              x_st <= S_IDLE;
            end
          end else if ((!dd_q[x_h].valid || dc_d_rdy[x_h]) && !ra_v[x_h] &&
                       !(c_go && dc_c[c_h].line == x_line)) begin
            // (a Release of this line in the same cycle goes first: both
            // would update the directory entry)
            coh_d_t d;
            d = '{valid: 1'b1, op: D_GRANTD, to_t: 1'b1, source: x_src, sink: '0, data: l_data[s][x_way]};
            unique case (x_op)
              A_NTOB: if (l_ov[s][x_way] || l_shr[s][x_way] != '0) begin
                        d.to_t = 1'b0;
                        l_shr[s][x_way] <= l_shr[s][x_way] | (N'(1) << x_h);
                      end else begin
                        l_ov[s][x_way] <= 1'b1; l_own[s][x_way] <= x_h;   // nobody else: E
                      end
              A_NTOT, A_BTOT: begin
                        // an upgrade whose copy is still valid needs no data
                        if (x_op == A_BTOT && l_shr[s][x_way][x_h]) d.op = D_GRANT;
                        l_shr[s][x_way] <= '0; l_ov[s][x_way] <= 1'b1; l_own[s][x_way] <= x_h;
                      end
              default: ;
            endcase
            dd_q[x_h] <= d;
            l_rr[s] <= {l_rr[s][WAYS-2:0], l_rr[s][WAYS-1]};
            x_st <= S_WAITE;
          end
        end
        S_WAITE: if (dc_e[x_h].valid) x_st <= S_IDLE;
        default: x_st <= S_IDLE;
      endcase
    end
  end

`ifdef KZ_L2C_TRACE
  always_ff @(posedge clk) if (rst_n) begin
    if (c_go) $display("%t C h%0d op=%0d param=%0d line=%h data=%h", $time, c_h, dc_c[c_h].op, dc_c[c_h].param, dc_c[c_h].line, dc_c[c_h].data[63:0]);
    if (a_go) $display("%t A pick=%0d op=%0d line=%h", $time, a_pick, a_req.op, a_req.line);
    if (dn_req.valid && dn_rsp.gnt) $display("%t MEM we=%0d line=%h data=%h", $time, dn_req.we, dn_req.addr[55:6], dn_req.wdata[63:0]);
    if (dn_rsp.rvalid) $display("%t MEM rsp line=%h data=%h", $time, x_line, dn_rsp.rdata[63:0]);
    for (int h = 0; h < N; h++) begin
      if (b_q[h].valid && dc_b_rdy[h]) $display("%t B h%0d toN=%0d line=%h", $time, h, b_q[h].to_n, b_q[h].line);
      if (dd_q[h].valid && dc_d_rdy[h]) $display("%t D h%0d op=%0d toT=%0d data=%h", $time, h, dd_q[h].op, dd_q[h].to_t, dd_q[h].data[63:0]);
    end
    if (x_st == S_LOOK) $display("%t LOOK line=%h st=%0d", $time, x_line, x_st);
  end
`endif
`ifdef KZ_ASSERT
  // directory invariants (the model's SWMR, seen from the L2)
  always_ff @(posedge clk) if (rst_n)
    for (int s = 0; s < SETS; s++)
      for (int w = 0; w < WAYS; w++) begin
        assert (!(l_v[s][w] && l_ov[s][w] && l_shr[s][w] != '0))
          else $error("l2c: set %0d way %0d has an owner and sharers", s, w);
        assert (l_v[s][w] || (l_shr[s][w] == '0 && !l_ov[s][w]))
          else $error("l2c: invalid line with L1 copies (inclusion)");
      end
  always_ff @(posedge clk) if (rst_n && c_go) begin
    logic [WW-1:0] w;
    assert (hit_of(dc_c[c_h].line, w)) else $error("l2c: C message for a line not in the L2 (inclusion)");
  end
`endif
endmodule
