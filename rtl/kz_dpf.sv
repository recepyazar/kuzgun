// ============================================================================
// D$ stride prefetcher (PC indexed, stream-pointer style)
//   Trained with every load/store address leaving the LSU A stage.  Each entry
//   (one per static memory instruction) keeps the last address, the stride,
//   a confidence counter and a prefetch pointer: the last address already
//   prefetched for this stream.
//   Once the stride is confirmed twice, every access of that instruction
//   advances the pointer by one step (64 B for strides below a line,
//   otherwise the stride) as long as the pointer stays within `pdist` steps
//   of the access, and queues that line.  The pointer restarts at the access
//   when the demand stream overtakes it or the stride changes.  Sub-line
//   strides touch every line several times, so their window fills quickly;
//   for large strides up to two steps are taken per access.
//   Prefetches never cross a 4 KiB page (the addresses are physical).
//   Requests wait in a small queue; while it is full the pointer does not
//   advance, so no line of the stream is skipped.
// ============================================================================
module kz_dpf
  import kz_pkg::*;
#(
  parameter int NE     = DC_PF_ENT,
  parameter int QN     = 8
) (
  input  logic        clk,
  input  logic        rst_n,
  input  logic        en,
  input  logic [3:0]  pdist,         // prefetch window in steps
  input  logic        t_valid,
  input  logic [63:0] t_pc,
  input  logic [55:0] t_pa,
  output logic        pf_req,
  output logic [49:0] pf_line,
  input  logic        pf_gnt
);
  localparam int EW = $clog2(NE);
  localparam int QW = $clog2(QN);

  logic               e_v    [NE];
  logic [11:0]        e_tag  [NE];
  logic [55:0]        e_last [NE];
  logic signed [20:0] e_str  [NE];
  logic [1:0]         e_conf [NE];
  logic [55:0]        e_pf   [NE];     // last prefetched address of the stream

  logic [49:0]   q_line [QN];
  logic [QW-1:0] q_head, q_tail;
  logic [QW:0]   q_cnt;

  function automatic logic [EW-1:0] idx_of(input logic [63:0] pc); return pc[EW:1] ^ pc[2*EW:EW+1]; endfunction
  function automatic logic [11:0]   tag_of(input logic [63:0] pc); return pc[EW+12:EW+1]; endfunction

  logic [EW-1:0]      ti;
  logic               thit;
  logic signed [56:0] dfull;
  logic               dsmall;     // |delta| < 4 KiB
  logic signed [20:0] delta;
  logic               same;
  assign ti     = idx_of(t_pc);
  assign thit   = e_v[ti] && e_tag[ti] == tag_of(t_pc);
  assign dfull  = $signed({1'b0, t_pa}) - $signed({1'b0, e_last[ti]});
  assign dsmall = (dfull < 57'sd4096) && (dfull > -57'sd4096);
  assign delta  = dsmall ? 21'(dfull) : 21'sd0;
  assign same   = thit && dsmall && delta == e_str[ti] && delta != 0;

  // up to two prefetch steps for this access
  logic               g_v [2];
  logic [55:0]        g_a [2];
  logic [55:0]        n_pf;              // new stream pointer
  always_comb begin
    logic               sm_str, pos;
    logic signed [20:0] step;
    logic signed [56:0] lead, win;
    logic [55:0]        p;
    int                 nsteps, room;
    room   = QN - int'(q_cnt) + ((pf_req && pf_gnt) ? 1 : 0);
    sm_str = (e_str[ti] < 21'sd64) && (e_str[ti] > -21'sd64);
    pos    = (e_str[ti] > 0);
    step   = sm_str ? (pos ? 21'sd64 : -21'sd64) : e_str[ti];
    nsteps = sm_str ? 1 : 2;
    win    = 57'($signed(step) * $signed({1'b0, pdist}));   // signed window in bytes
    lead   = $signed({1'b0, e_pf[ti]}) - $signed({1'b0, t_pa});
    // restart the pointer when the demand stream overtook it
    p      = ((pos && lead <= 0) || (!pos && lead >= 0) || e_conf[ti] < 2'd2) ? t_pa : e_pf[ti];
    for (int k = 0; k < 2; k++) begin
      logic signed [56:0] nx, ahead;
      nx    = $signed({1'b0, p}) + 57'($signed(step));
      ahead = nx - $signed({1'b0, t_pa});
      g_v[k] = en && t_valid && same && e_conf[ti] >= 2'd1 && k < nsteps &&
               k < room && (pos ? (ahead <= win) : (ahead >= win)) &&
               (nx[55:12] == t_pa[55:12]);            // stay inside the page
      g_a[k] = 56'(nx);
      if (g_v[k]) p = 56'(nx);
    end
    n_pf = p;
  end

  assign pf_req  = en && q_cnt != 0;
  assign pf_line = q_line[q_head];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < NE; i++) begin
        e_v[i] <= 1'b0; e_conf[i] <= '0; e_str[i] <= '0; e_last[i] <= '0; e_tag[i] <= '0; e_pf[i] <= '0;
      end
      q_head <= '0; q_tail <= '0; q_cnt <= '0;
    end else begin
      logic [QW:0]   cnt;
      logic [QW-1:0] hd, tl;
      cnt = q_cnt; hd = q_head; tl = q_tail;
      if (pf_req && pf_gnt) begin hd = hd + 1'b1; cnt = cnt - 1'b1; end

      // training
      if (t_valid) begin
        if (!thit) begin
          e_v[ti] <= 1'b1; e_tag[ti] <= tag_of(t_pc); e_last[ti] <= t_pa; e_str[ti] <= '0;
          e_conf[ti] <= '0; e_pf[ti] <= t_pa;
        end else begin
          e_last[ti] <= t_pa;
          if (same) begin
            if (e_conf[ti] != 2'd3) e_conf[ti] <= e_conf[ti] + 1'b1;
            e_pf[ti] <= n_pf;
          end else if (!dsmall || delta != 0) begin
            e_str[ti]  <= delta;
            e_conf[ti] <= '0;
            e_pf[ti]   <= t_pa;
          end
        end
      end

      // enqueue new lines (the pointer only advances over queued lines)
      for (int k = 0; k < 2; k++)
        if (g_v[k]) begin
          q_line[tl] <= g_a[k][55:6];
          tl = tl + 1'b1;
          cnt = cnt + 1'b1;
        end
      q_head <= hd; q_tail <= tl; q_cnt <= cnt;
      if (!en) begin q_cnt <= '0; q_head <= '0; q_tail <= '0; end
    end
  end
endmodule
