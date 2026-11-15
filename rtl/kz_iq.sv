// Generic collapsing-free issue queue with oldest-first select.
//  * up to 2 enqueues / cycle (from rename/dispatch)
//  * P issue ports, each with an allowed-FU mask
//  * wakeup via tag broadcast
module kz_iq
  import kz_pkg::*;
#(
  parameter int N = 16,
  parameter int P = 2
) (
  input  logic               clk,
  input  logic               rst_n,
  input  logic               flush,
  input  logic [ROB_W-1:0]   rob_head,
  // enqueue
  input  logic               enq_valid [DEC_W],
  input  uop_t               enq_uop   [DEC_W],
  input  logic [2:0]         enq_rdy   [DEC_W],
  output logic [$clog2(N):0] free_cnt,
  // wakeup
  input  logic [NUM_WAKE-1:0] wk_valid,
  input  logic [PREG_W-1:0]  wk_tag [NUM_WAKE],
  // issue
  input  logic [7:0]         port_fu_ok [P],   // bit per fu_e
  input  logic               port_en [P],
  output logic               iss_valid [P],
  output uop_t               iss_uop [P]
);
  logic          v   [N];
  uop_t          u   [N];
  logic [2:0]    rdy [N];

  function automatic logic woken(input logic [PREG_W-1:0] p, input logic [NUM_WAKE-1:0] vv,
                                 input logic [PREG_W-1:0] t [NUM_WAKE]);
    logic r;
    r = 1'b0;
    for (int i = 0; i < NUM_WAKE; i++) if (vv[i] && t[i] == p) r = 1'b1;
    return r;
  endfunction

  always_comb begin
    int c;
    c = 0;
    for (int i = 0; i < N; i++) if (!v[i]) c++;
    free_cnt = ($clog2(N)+1)'(c);
  end

  // ---------------------------------------------------------------- select
  int sel [P];
  always_comb begin
    logic [N-1:0] taken;
    taken = '0;
    for (int p = 0; p < P; p++) begin
      logic [ROB_W-1:0] best_age;
      sel[p] = -1;
      best_age = '1;
      for (int i = 0; i < N; i++) begin
        logic [ROB_W-1:0] age;
        age = u[i].rob_idx - rob_head;
        if (port_en[p] && v[i] && !taken[i] && (&rdy[i]) && port_fu_ok[p][u[i].fu] &&
            (sel[p] < 0 || age < best_age)) begin
          sel[p]   = i;
          best_age = age;
        end
      end
      if (sel[p] >= 0) taken[sel[p]] = 1'b1;
      iss_valid[p] = (sel[p] >= 0);
      iss_uop[p]   = (sel[p] >= 0) ? u[sel[p]] : '0;
    end
  end

  // ---------------------------------------------------------------- update
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < N; i++) begin v[i] <= 1'b0; u[i] <= '0; rdy[i] <= '0; end
    end else if (flush) begin
      for (int i = 0; i < N; i++) v[i] <= 1'b0;
    end else begin
      // wakeup
      for (int i = 0; i < N; i++) begin
        if (v[i]) begin
          if (u[i].rs1_en && woken(u[i].prs1, wk_valid, wk_tag)) rdy[i][0] <= 1'b1;
          if (u[i].rs2_en && woken(u[i].prs2, wk_valid, wk_tag)) rdy[i][1] <= 1'b1;
          if (u[i].rs3_en && woken(u[i].prs3, wk_valid, wk_tag)) rdy[i][2] <= 1'b1;
        end
      end
      // issue
      for (int p = 0; p < P; p++) if (sel[p] >= 0) v[sel[p]] <= 1'b0;
      // enqueue into free slots
      // (lane k takes the lowest free slot not taken by a lower lane; bounded
      // loops only, so synthesis front ends can unroll it)
      begin
        logic [N-1:0] taken;
        logic         found;
        taken = '0;
        for (int k = 0; k < DEC_W; k++) begin
          found = 1'b0;
          for (int i = 0; i < N; i++) begin
            if (enq_valid[k] && !found && !v[i] && !taken[i]) begin
              v[i]   <= 1'b1;
              u[i]   <= enq_uop[k];
              rdy[i] <= enq_rdy[k];
              taken[i] = 1'b1;
              found    = 1'b1;
            end
          end
        end
      end
    end
  end
`ifdef FORMAL
  // ---------------------------------------------------------------- formal (formal/iq)
  logic f_past = 1'b0;
  logic [$clog2(N):0] f_nv, f_nv_q;
  int   f_ne, f_ni, f_ne_q, f_ni_q;
  logic f_flush_q, f_rst_q;
  always_comb begin
    f_nv = ($clog2(N)+1)'(N) - free_cnt;
    f_ne = 0; f_ni = 0;
    for (int k = 0; k < DEC_W; k++) if (enq_valid[k]) f_ne++;
    for (int p = 0; p < P; p++) if (sel[p] >= 0) f_ni++;
    if (!f_past) assume (!rst_n);   // reset in the first cycle
    // environment: dispatch never sends more than there is room for
    assume (f_ne <= int'(free_cnt));
    if (rst_n) begin
      for (int p = 0; p < P; p++) begin
        if (sel[p] >= 0) begin
          // P2: only a valid, ready entry of an allowed FU on an enabled port
          assert (v[sel[p]] && (&rdy[sel[p]]) && port_fu_ok[p][u[sel[p]].fu] && port_en[p]);
          // P4: oldest first among the entries this port could take
          for (int i = 0; i < N; i++) begin
            logic other;
            other = 1'b0;
            for (int q = 0; q < p; q++) if (sel[q] == i) other = 1'b1;
            if (v[i] && (&rdy[i]) && port_fu_ok[p][u[i].fu] && !other)
              assert (ROB_W'(u[sel[p]].rob_idx - rob_head) <= ROB_W'(u[i].rob_idx - rob_head));
          end
        end
        // P1: no entry on two ports
        for (int q = p + 1; q < P; q++) assert (!(sel[p] >= 0 && sel[p] == sel[q]));
      end
    end
  end
  always_ff @(posedge clk) begin
    f_past <= 1'b1; f_nv_q <= f_nv; f_ne_q <= f_ne; f_ni_q <= f_ni; f_flush_q <= flush; f_rst_q <= rst_n;
  end
  // P3: entries are conserved: valid' = valid - issued + enqueued
  always_comb
    if (f_past && f_rst_q && rst_n && !f_flush_q)
      assert (int'(f_nv) == int'(f_nv_q) - f_ni_q + f_ne_q);
`endif
endmodule
