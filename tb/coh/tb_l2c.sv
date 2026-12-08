// Unit testbench for kz_l2c (coherent L2, M3): N mock L1 D$s that follow
// the protocol (MESI + probes, plans/tr/coherence_spec.md) and make random
// requests on a small pool of lines that collide in a small L2 (evictions
// with back-invalidation), N mock I$s doing Gets, and a memory model.
// Checks every cycle / every message:
//   * SWMR: a line with a T copy (E/M) in one L1 has no other copy
//   * data value: every Grant / GrantData / AccessAckData carries the last
//     value stored to that line (a store happens only in E/M)
//   * liveness: every L1 request completes within LIM cycles
// Run: tb/coh/run_l2c.sh [harts] [seed] [cycles]
`timescale 1ns/1ps
module tb_l2c;
  import kz_pkg::*;
  localparam int N     = `TB_N;
  localparam int NL    = 12;               // lines in the pool
  localparam int SETS  = 2, WAYS = 2;      // tiny L2: constant evictions
  localparam int LIM   = 4000;
  int unsigned seed = 1, cycles = 200000;

  logic clk = 0, rst_n = 0;
  always #5 clk = !clk;

  coh_a_t dc_a [N]; logic dc_a_rdy [N];
  coh_b_t dc_b [N]; logic dc_b_rdy [N];
  coh_c_t dc_c [N]; logic dc_c_rdy [N];
  coh_d_t dc_d [N]; logic dc_d_rdy [N];
  coh_e_t dc_e [N]; logic dc_e_rdy [N];
  coh_a_t ic_a [N]; logic ic_a_rdy [N];
  coh_d_t ic_d [N]; logic ic_d_rdy [N];
  line_req_t dn_req; line_rsp_t dn_rsp;

  kz_l2c #(.N(N), .SETS(SETS), .WAYS(WAYS)) dut (.*);

  // lines: spread over both L2 sets, far apart in memory
  function automatic logic [49:0] line_of(int i); return 50'(32'h20000 + i * 7); endfunction
  function automatic int idx_of(logic [49:0] l);
    for (int i = 0; i < NL; i++) if (line_of(i) == l) return i;
    return -1;
  endfunction

  // ------------------------------------------------------------ memory model
  logic [63:0] mem [NL];
  int          m_cnt;                       // latency counter of the read in flight
  logic        m_busy;
  logic [49:0] m_line;
  logic [MID_W-1:0] m_id;
  always_comb begin
    dn_rsp = '0;
    dn_rsp.gnt = dn_req.valid && !m_busy;
    dn_rsp.rvalid = m_busy && m_cnt == 0;
    dn_rsp.rdata = {448'd0, mem[idx_of(m_line)]};
    dn_rsp.rid = m_id;
  end
  always_ff @(posedge clk) begin
    if (!rst_n) begin m_busy <= 0; m_cnt <= 0; end
    else begin
      if (dn_rsp.gnt) begin
        if (dn_req.we) mem[idx_of(dn_req.addr[55:6])] <= dn_req.wdata[63:0];
        else begin m_busy <= 1; m_line <= dn_req.addr[55:6]; m_id <= dn_req.id; m_cnt <= 3 + int'($urandom % 20); end
      end
      if (m_busy && m_cnt > 0) m_cnt <= m_cnt - 1;
      if (dn_rsp.rvalid) m_busy <= 0;
    end
  end

  // ------------------------------------------------------------ golden
  logic [63:0] gold [NL];
  int          nstore, ngrant, nget, nprobe, nrel;

  // ------------------------------------------------------------ mock L1s
  typedef enum logic [2:0] { L_I, L_S, L_E, L_M } ls_e;
  ls_e         st   [N][NL];
  logic [63:0] dat  [N][NL];
  // one outstanding request per L1 (acquire or release)
  typedef enum logic [2:0] { R_NONE, R_ACQ, R_REL } rq_e;
  rq_e         rq   [N];
  a_op_e       rq_op[N];
  int          rq_l [N];
  int          rq_age [N];
  logic        rq_lost [N];                 // SM_D got Probe(toN): copy gone (-> IM_D)
  // C queue per L1 (ProbeAcks and Releases in order)
  // (fixed arrays: Verilator 5.028 mixes up an unpacked array of queues
  // when N is not a power of two)
  localparam int CQD = 16;
  coh_c_t      cqa  [N][CQD];
  int          cqn  [N];
  task automatic cq_push(int h, coh_c_t c);
    if (cqn[h] >= CQD) begin $display("FAIL: hart %0d: C queue overflow", h); $fatal(1); end
    cqa[h][cqn[h]] = c; cqn[h]++;
  endtask
  task automatic cq_pop(int h);
    for (int i = 0; i < CQD - 1; i++) cqa[h][i] = cqa[h][i + 1];
    cqn[h]--;
  endtask
  logic        e_pend [N];
  logic [SINK_W-1:0] e_sink [N];
  // I$ Get
  logic        ig_out [N];
  int          ig_l   [N];
  int          ig_age [N];

  for (genvar h = 0; h < N; h++) begin : g_l1
    assign dc_b_rdy[h] = 1'b1;
    assign dc_d_rdy[h] = 1'b1;
    assign ic_d_rdy[h] = 1'b1;
  end

  task automatic check_swmr();
    for (int l = 0; l < NL; l++) begin
      int nt, nb;
      nt = 0; nb = 0;
      for (int h = 0; h < N; h++) begin
        if (st[h][l] inside {L_E, L_M}) nt++;
        if (st[h][l] == L_S) nb++;
      end
      if (nt > 1 || (nt == 1 && nb > 0)) begin
        $display("FAIL: SWMR on line %0d (T copies %0d, B copies %0d)", l, nt, nb); $fatal(1);
      end
    end
  endtask

  initial begin
    void'($value$plusargs("seed=%d", seed));
    void'($value$plusargs("cycles=%d", cycles));
    void'($urandom(seed));
    for (int l = 0; l < NL; l++) begin mem[l] = 64'(l) << 32; gold[l] = 64'(l) << 32; end
    for (int h = 0; h < N; h++) begin
      for (int l = 0; l < NL; l++) begin st[h][l] = L_I; dat[h][l] = '0; end
      cqn[h] = 0; rq[h] = R_NONE; rq_age[h] = 0; e_pend[h] = 0; ig_out[h] = 0; ig_age[h] = 0; rq_lost[h] = 0;
      dc_a[h] = '0; ic_a[h] = '0; dc_c[h] = '0; dc_e[h] = '0;
    end
    nstore = 0; ngrant = 0; nget = 0; nprobe = 0; nrel = 0;
    repeat (3) @(posedge clk);
    rst_n = 1;
    for (int unsigned cyc = 0; cyc < cycles; cyc++) begin
      @(posedge clk);
      #1;
      for (int h = 0; h < N; h++) begin
        // ---- messages accepted at this edge
        if (dc_a[h].valid && dc_a_rdy_q[h]) dc_a[h].valid = 1'b0;
        if (ic_a[h].valid && ic_a_rdy_q[h]) ic_a[h].valid = 1'b0;
        if (cqn[h] > 0 && dc_c_rdy_q[h]) cq_pop(h);
        if (e_pend[h] && dc_e_rdy_q[h]) e_pend[h] = 1'b0;
        // ---- B: probe
        if (dc_b_q[h].valid) begin
          int l;
          coh_c_t c;
          l = idx_of(dc_b_q[h].line);
          nprobe++;
`ifdef KZ_L2C_TRACE
          $display("%t TB h%0d got B toN=%0d line=%h (idx %0d) state=%0d", $time, h, dc_b_q[h].to_n, dc_b_q[h].line, l, st[h][l]);
`endif
          c = '{valid: 1'b1, op: C_PACK, param: SH_NTON, line: dc_b_q[h].line, source: '0, data: '0};
          unique case (st[h][l])
            L_M: begin c.op = C_PACKD; c.data = {448'd0, dat[h][l]};
                       c.param = dc_b_q[h].to_n ? SH_TTON : SH_TTOB; st[h][l] = dc_b_q[h].to_n ? L_I : L_S; end
            L_E: begin c.param = dc_b_q[h].to_n ? SH_TTON : SH_TTOB; st[h][l] = dc_b_q[h].to_n ? L_I : L_S; end
            L_S: if (dc_b_q[h].to_n) begin c.param = SH_BTON; st[h][l] = L_I;
                   if (rq[h] == R_ACQ && rq_l[h] == l && rq_op[h] == A_BTOT) rq_lost[h] = 1'b1; end
                 else c.param = SH_BTOB;
            default: c.param = SH_NTON;
          endcase
          cq_push(h, c);
        end
        // ---- D: grant / release ack
        if (dc_d_q[h].valid) begin
          coh_d_t d;
          d = dc_d_q[h];
          if (d.op == D_RELACK) begin
            if (rq[h] != R_REL) begin $display("FAIL: hart %0d: unexpected ReleaseAck", h); $fatal(1); end
            rq[h] = R_NONE; nrel++;
          end else begin
            int l;
            l = rq_l[h];
            if (rq[h] != R_ACQ) begin $display("FAIL: hart %0d: unexpected Grant", h); $fatal(1); end
            if (d.op == D_GRANTD) begin
              if (d.data[63:0] !== gold[l]) begin
                $display("FAIL: hart %0d line %0d: GrantData 0x%h, last store 0x%h", h, l, d.data[63:0], gold[l]); $fatal(1);
              end
              dat[h][l] = d.data[63:0];
            end else if (rq_lost[h] || st[h][l] != L_S) begin
              $display("FAIL: hart %0d line %0d: Grant without data but no valid copy", h, l); $fatal(1);
            end
            st[h][l] = d.to_t ? (rq_op[h] == A_NTOB ? L_E : L_M) : L_S;
            if (rq_op[h] != A_NTOB) begin              // the store that wanted T
              dat[h][l] = {32'(h + 1), 32'(cyc)}; gold[l] = dat[h][l]; st[h][l] = L_M; nstore++;
            end
            rq[h] = R_NONE; rq_lost[h] = 0; e_pend[h] = 1'b1; e_sink[h] = d.sink; ngrant++;
          end
        end
        // ---- I$ D
        if (ic_d_q[h].valid) begin
          if (!ig_out[h]) begin $display("FAIL: hart %0d: unexpected AccessAckData", h); $fatal(1); end
          if (ic_d_q[h].data[63:0] !== gold[ig_l[h]]) begin
            $display("FAIL: hart %0d I$ Get line %0d: 0x%h, last store 0x%h", h, ig_l[h], ic_d_q[h].data[63:0], gold[ig_l[h]]); $fatal(1);
          end
          ig_out[h] = 0; nget++;
        end
        // ---- new activity
        if (rq[h] != R_NONE) begin
          if (++rq_age[h] > LIM) begin
            $display("FAIL: hart %0d: request stuck for %0d cycles (op %0d line %0d)", h, LIM, rq_op[h], rq_l[h]);
            for (int t = 0; t < 8; t++)
              $display("  slot %0d st=%0d line=%h pl=%h pend=%b h=%0d ic=%0d way=%0d res=%0d vact=%0d vl=%h", t, dut.x_st[t], dut.x_line[t], dut.x_pl[t],
                       dut.x_pend[t], dut.x_h[t], dut.x_ic[t], dut.x_way[t], dut.x_wres[t], dut.x_vact[t], dut.x_vl[t]);
            for (int g = 0; g < N; g++) $display("  hart %0d: bq_n=%0d cq=%0d rq=%0d e_pend=%0d dc_a.valid=%0d line=%h", g, dut.bq_n[g], cqn[g], rq[g], e_pend[g], dc_a[g].valid, dc_a[g].line);
            $fatal(1);
          end
        end else if (!e_pend[h] && $urandom % 4 == 0) begin
          int l, act;
          l = $urandom % NL; act = $urandom % 10;
          rq_age[h] = 0;
          if (act < 4) begin                                    // load
            if (st[h][l] == L_I) begin
              rq[h] = R_ACQ; rq_op[h] = A_NTOB; rq_l[h] = l;
              dc_a[h] = '{valid: 1'b1, op: A_NTOB, line: line_of(l), source: SRC_W'(6'h10)};
            end else if (dat[h][l] !== gold[l] && st[h][l] != L_I) begin
              $display("FAIL: hart %0d line %0d: load hit 0x%h, last store 0x%h", h, l, dat[h][l], gold[l]); $fatal(1);
            end
          end else if (act < 8) begin                           // store
            if (st[h][l] inside {L_E, L_M}) begin
              dat[h][l] = {32'(h + 1), 32'(cyc)}; gold[l] = dat[h][l]; st[h][l] = L_M; nstore++;
            end else begin
              rq[h] = R_ACQ; rq_op[h] = st[h][l] == L_S ? A_BTOT : A_NTOT; rq_l[h] = l; rq_lost[h] = 0;
              dc_a[h] = '{valid: 1'b1, op: rq_op[h], line: line_of(l), source: SRC_W'(6'h10)};
            end
          end else if (st[h][l] != L_I) begin                   // evict
            coh_c_t c;
            c = '{valid: 1'b1, op: C_REL, param: SH_BTON, line: line_of(l), source: SRC_W'(6'h10), data: '0};
            if (st[h][l] == L_E) c.param = SH_TTON;
            if (st[h][l] == L_M) begin c.op = C_RELD; c.param = SH_TTON; c.data = {448'd0, dat[h][l]}; end
            st[h][l] = L_I;
            rq[h] = R_REL; rq_l[h] = l;
            cq_push(h, c);
          end
        end
        if (ig_out[h]) begin
          if (++ig_age[h] > LIM) begin $display("FAIL: hart %0d: I$ Get stuck", h); $fatal(1); end
        end else if (!ic_a[h].valid && $urandom % 16 == 0) begin
          ig_l[h] = $urandom % NL; ig_out[h] = 1; ig_age[h] = 0;
          ic_a[h] = '{valid: 1'b1, op: A_GET, line: line_of(ig_l[h]), source: SRC_W'(6'h00)};
        end
      end
      for (int h = 0; h < N; h++) begin
        dc_c[h] = cqn[h] > 0 ? cqa[h][0] : '0;
        dc_e[h] = '{valid: e_pend[h], sink: e_sink[h]};
      end
      check_swmr();
    end
    $display("PASS: %0d harts, %0d cycles: %0d grants, %0d stores, %0d I$ gets, %0d probes, %0d releases",
             N, cycles, ngrant, nstore, nget, nprobe, nrel);
    $finish;
  end

  // DUT outputs / readies as they were at the last edge (the mock acts after it)
  logic   dc_a_rdy_q [N], ic_a_rdy_q [N], dc_c_rdy_q [N], dc_e_rdy_q [N];
  coh_b_t dc_b_q [N];
  coh_d_t dc_d_q [N], ic_d_q [N];
  always @(posedge clk)
    for (int h = 0; h < N; h++) begin
      dc_a_rdy_q[h] <= dc_a_rdy[h]; ic_a_rdy_q[h] <= ic_a_rdy[h];
      dc_c_rdy_q[h] <= dc_c_rdy[h]; dc_e_rdy_q[h] <= dc_e_rdy[h];
      dc_b_q[h] <= dc_b[h] ; dc_d_q[h] <= dc_d[h]; ic_d_q[h] <= ic_d[h];
    end
endmodule
