// ============================================================================
// Unified L2 cache (shared by the I$ and the D$)
//   * SETS x WAYS x 64 B lines (default 512 x 8 = 256 KiB), tree pseudo-LRU
//   * non-blocking: up to MSHR outstanding line misses; a read to a line that
//     is already being fetched is merged into that MSHR (secondary miss)
//   * write-back; L1 writebacks are full lines, so a write miss allocates the
//     line without fetching it (non-inclusive with respect to the L1s)
//   * one upstream request per cycle; a hit returns LAT cycles after it was
//     accepted, a miss returns when DRAM delivers the line
//   * every request to DRAM goes through one in-order FIFO, so a victim
//     writeback always reaches DRAM before a later read of that line
//
// Arrays are single-port SRAMs (kz_sram.sv), accessed serially like most L2s:
//   tags : SETS x (WAYS * TAGW)       - all ways of a set read at once
//   data : (SETS * WAYS) x 512 bits   - one line per access
// Valid, dirty and PLRU state are flops.  Requests (upstream reads/writes and
// the installation of lines that came back from DRAM) flow in order through
//   P0  accept, tag read
//   P1  tag compare; hit / merge / miss / victim decision, tag write,
//       state update, MSHR allocation, DRAM FIFO push (in order)
//   P2  data array access: read a hit or a victim, write a line (a dirty
//       victim takes two cycles: read, then write)
//   ->  read data lands (cycle after P2) in the hit-response pool, the MSHR
//       buffer (install of a line an L1 wrote meanwhile) or the DRAM FIFO
// A P1 tag write takes the tag port, so no request is accepted in that cycle.
// Missed lines wait in their MSHR buffer and are returned to every merged
// requester from there once they are installed.
// ============================================================================
module kz_l2
  import kz_pkg::*;
#(
  parameter int SETS = L2_SETS,
  parameter int WAYS = L2_WAYS,
  parameter int LAT  = L2_LAT,
  parameter int NM   = L2_MSHR,
  parameter int MISS_DLY = 4,      // tag check before a miss is sent to DRAM
  parameter int NP   = 16,         // hit response pool
  parameter int DQ   = 8           // DRAM request FIFO
) (
  input  logic      clk,
  input  logic      rst_n,
  input  line_req_t up_req,
  output line_rsp_t up_rsp,
  output line_req_t dn_req,
  input  line_rsp_t dn_rsp
);
`ifdef KZ_TRACE
  import "DPI-C" function void kz_stat(input int id, input int n);
`endif
  localparam int IW   = $clog2(SETS);
  localparam int WW   = $clog2(WAYS);
  localparam int TAGW = 50 - IW;           // line address = addr[55:6]
  localparam int MW   = $clog2(NM);
  localparam int PW   = $clog2(NP);
  localparam int DW   = $clog2(DQ);
  localparam int NID  = 1 << MID_W;

  typedef logic [49:0] line_t;
  function automatic logic [IW-1:0]   set_of(input line_t l); return l[IW-1:0]; endfunction
  function automatic logic [TAGW-1:0] tag_of(input line_t l); return l[49 -: TAGW]; endfunction

  // ---------------------------------------------------------------- flop state
  logic            valid [SETS][WAYS];
  logic            dirty [SETS][WAYS];
  logic [WAYS-2:0] plru  [SETS];

  // tree PLRU: bit=0 -> victim on the left half
  function automatic logic [WW-1:0] plru_victim(input logic [WAYS-2:0] t);
    int n;
    logic [WW-1:0] w;
    n = 0; w = '0;
    for (int l = 0; l < WW; l++) begin
      w = {w[WW-2:0], t[n]};
      n = 2 * n + 1 + int'(t[n]);
    end
    return w;
  endfunction
  function automatic logic [WAYS-2:0] plru_touch(input logic [WAYS-2:0] t, input logic [WW-1:0] w);
    int n;
    logic [WAYS-2:0] r;
    r = t; n = 0;
    for (int l = 0; l < WW; l++) begin
      logic b;
      b = w[WW-1-l];
      r[n] = !b;                // point away from the touched way
      n = 2 * n + 1 + int'(b);
    end
    return r;
  endfunction

  // ---------------------------------------------------------------- MSHRs, pool, DRAM FIFO
  typedef enum logic [2:0] { M_FREE, M_WAIT, M_FILLED, M_INST, M_RESP } ms_e;
  ms_e              m_st   [NM];
  line_t            m_line [NM];
  logic [511:0]     m_data [NM];
  logic [NID-1:0]   m_wait [NM];

  logic             p_v    [NP];
  logic             p_dv   [NP];          // data has arrived from the array
  logic [MID_W-1:0] p_id   [NP];
  logic [511:0]     p_data [NP];
  logic [63:0]      p_rdy  [NP];

  logic             q_we   [DQ];
  logic             q_dv   [DQ];          // writeback data has been read from the array
  logic [MID_W-1:0] q_id   [DQ];
  line_t            q_line [DQ];
  logic [511:0]     q_data [DQ];
  logic [63:0]      q_rdy  [DQ];
  logic [DW-1:0]    q_head, q_tail;
  logic [DW:0]      q_cnt;

  logic [63:0]      now;

  // ---------------------------------------------------------------- pipeline registers
  typedef enum logic [1:0] { OP_RD, OP_WR, OP_IN } op_e;
  logic             p1_v;
  op_e              p1_op;
  line_t            p1_line;
  logic [MID_W-1:0] p1_id;
  logic [511:0]     p1_wd;
  logic [MW-1:0]    p1_m;              // install: the MSHR
  logic [63:0]      p1_t;              // accept time

  typedef enum logic [1:0] { DK_POOL, DK_MSHR, DK_FIFO } dk_e;
  logic             p2_v;
  logic             p2_rd, p2_wr;      // read (hit / L1-written line / victim), write
  logic             p2_first;          // dirty victim: read first, write in the next cycle
  logic [IW+WW-1:0] p2_a;
  logic [511:0]     p2_wd;
  dk_e              p2_k;
  logic [PW-1:0]    p2_pi;
  logic [MW-1:0]    p2_m;
  logic [DW-1:0]    p2_qi;

  logic             dq_v;              // data array read result this cycle
  dk_e              dq_k;
  logic [PW-1:0]    dq_pi;
  logic [MW-1:0]    dq_m;
  logic [DW-1:0]    dq_qi;

  // ---------------------------------------------------------------- arrays
  logic                 t_en, t_we;
  logic [IW-1:0]        t_addr;
  logic [WAYS-1:0]      t_wm;
  logic [TAGW-1:0]      t_wtag;
  logic [WAYS*TAGW-1:0] t_q;
  kz_sram_sp #(.DEPTH(SETS), .WIDTH(WAYS*TAGW), .NSLICE(WAYS)) u_tag (
    .clk, .en(t_en), .we(t_we), .addr(t_addr), .wdata({WAYS{t_wtag}}), .wmask(t_wm), .rdata(t_q)
  );
  logic                 d_en, d_we;
  logic [511:0]         d_q;
  kz_sram_sp #(.DEPTH(SETS*WAYS), .WIDTH(512), .NSLICE(1)) u_data (
    .clk, .en(d_en), .we(d_we), .addr(p2_a), .wdata(p2_wd), .wmask(1'b1), .rdata(d_q)
  );

  // ---------------------------------------------------------------- free lists
  logic          m_free_v;
  logic [MW-1:0] m_free_i;
  logic [MW:0]   m_nfree;
  logic          p_free_v;
  logic [PW-1:0] p_free_i;
  logic          in_v;               // a filled MSHR waits for installation
  logic [MW-1:0] in_m;
  always_comb begin
    m_free_v = 1'b0; m_free_i = '0; m_nfree = '0;
    for (int i = NM - 1; i >= 0; i--) if (m_st[i] == M_FREE) begin m_free_v = 1'b1; m_free_i = MW'(i); m_nfree = m_nfree + 1'b1; end
    p_free_v = 1'b0; p_free_i = '0;
    for (int i = NP - 1; i >= 0; i--) if (!p_v[i]) begin p_free_v = 1'b1; p_free_i = PW'(i); end
    in_v = 1'b0; in_m = '0;
    for (int i = NM - 1; i >= 0; i--) if (m_st[i] == M_FILLED) begin in_v = 1'b1; in_m = MW'(i); end
  end

  logic [DW:0] q_space;
  assign q_space = (DW+1)'(DQ) - q_cnt;

  // ---------------------------------------------------------------- P1: tag compare and decision
  logic [IW-1:0] s1;
  logic          h1;                 // line present
  logic [WW-1:0] w1;                 // hit way or victim
  logic          vwb1;               // victim is dirty (writeback)
  logic          mh1;                // matching MSHR (read: secondary miss)
  logic [MW-1:0] mi1;
  logic          tw1;                // P1 writes the tag array
  logic          push1;              // P1 pushes a DRAM FIFO entry
  logic          pool1;              // P1 needs a pool entry
  logic          p1_go;
  logic          p2_go;
  always_comb begin
    s1 = set_of(p1_line);
    h1 = 1'b0; w1 = '0;
    for (int w = 0; w < WAYS; w++)
      if (valid[s1][w] && t_q[w*TAGW +: TAGW] == tag_of(p1_line)) begin h1 = 1'b1; w1 = WW'(w); end
    if (!h1) begin
      logic f;
      f = 1'b0; w1 = plru_victim(plru[s1]);
      for (int w = 0; w < WAYS; w++) if (!f && !valid[s1][w]) begin f = 1'b1; w1 = WW'(w); end
    end
    vwb1 = !h1 && valid[s1][w1] && dirty[s1][w1];
    mh1 = 1'b0; mi1 = '0;
    for (int i = 0; i < NM; i++) if (m_st[i] != M_FREE && m_line[i] == p1_line) begin mh1 = 1'b1; mi1 = MW'(i); end
    tw1   = p1_v && p1_op != OP_RD && !h1;
    push1 = p1_v && ((p1_op == OP_RD && !h1 && !mh1) || (p1_op != OP_RD && vwb1));
    pool1 = p1_v && p1_op == OP_RD && h1;
    p2_go = p2_v && !(p2_rd && p2_wr && p2_first);
    p1_go = p1_v && (!p2_v || p2_go) && (!push1 || q_space != 0) && (!pool1 || p_free_v);
  end

  // ---------------------------------------------------------------- P0: accept
  // The tag port is free unless P1 writes it; a new request enters only when
  // P1 moves on.  Installs first (they free MSHRs).  An upstream read keeps an
  // MSHR in reserve for a possible miss (the one in P1 may take one now).
  logic p0_ok, in_go, u_gnt;
  always_comb begin
    p0_ok = (!p1_v || p1_go) && !(tw1 && p1_go);
    in_go = p0_ok && in_v;
    u_gnt = p0_ok && !in_v && up_req.valid &&
            (up_req.we || m_nfree > ((p1_v && p1_op == OP_RD) ? 1 : 0));
    t_en   = in_go || u_gnt || (tw1 && p1_go);
    t_we   = tw1 && p1_go;
    t_addr = t_we ? s1 : (in_go ? set_of(m_line[in_m]) : set_of(up_req.addr[55:6]));
    t_wm   = WAYS'(1) << w1;
    t_wtag = tag_of(p1_line);
  end

  // ---------------------------------------------------------------- P2: data array
  always_comb begin
    d_en = p2_v;
    d_we = p2_wr && !(p2_rd && p2_first);
  end

  // ---------------------------------------------------------------- upstream response
  logic          r_mv;            // an MSHR in RESP has a waiter
  logic [MW-1:0] r_mi;
  logic [MID_W-1:0] r_mid;
  logic          r_pv;
  logic [PW-1:0] r_pi;
  always_comb begin
    r_mv = 1'b0; r_mi = '0; r_mid = '0;
    for (int i = NM - 1; i >= 0; i--) if (m_st[i] == M_RESP && m_wait[i] != '0) begin r_mv = 1'b1; r_mi = MW'(i); end
    for (int k = NID - 1; k >= 0; k--) if (m_wait[r_mi][k]) r_mid = MID_W'(k);
    // oldest ready pool entry
    r_pv = 1'b0; r_pi = '0;
    for (int i = 0; i < NP; i++)
      if (p_v[i] && p_dv[i] && p_rdy[i] <= now && (!r_pv || p_rdy[i] < p_rdy[r_pi])) begin r_pv = 1'b1; r_pi = PW'(i); end
  end

  always_comb begin
    up_rsp = '0;
    up_rsp.gnt = u_gnt;
    if (r_mv) begin
      up_rsp.rvalid = 1'b1; up_rsp.rid = r_mid; up_rsp.rdata = m_data[r_mi];
    end else if (r_pv) begin
      up_rsp.rvalid = 1'b1; up_rsp.rid = p_id[r_pi]; up_rsp.rdata = p_data[r_pi];
    end
  end

  // ---------------------------------------------------------------- downstream
  always_comb begin
    dn_req = '0;
    if (q_cnt != 0 && q_rdy[q_head] <= now && q_dv[q_head]) begin
      dn_req.valid = 1'b1;
      dn_req.we    = q_we[q_head];
      dn_req.id    = q_id[q_head];
      dn_req.addr  = {q_line[q_head], 6'd0};
      dn_req.wdata = q_data[q_head];
    end
  end

  // ---------------------------------------------------------------- sequential
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int s = 0; s < SETS; s++) begin
        plru[s] <= '0;
        for (int w = 0; w < WAYS; w++) begin valid[s][w] <= 1'b0; dirty[s][w] <= 1'b0; end
      end
      for (int i = 0; i < NM; i++) begin m_st[i] <= M_FREE; m_line[i] <= '0; m_wait[i] <= '0; end
      for (int i = 0; i < NP; i++) begin p_v[i] <= 1'b0; p_dv[i] <= 1'b0; end
      for (int i = 0; i < DQ; i++) q_dv[i] <= 1'b0;
      q_head <= '0; q_tail <= '0; q_cnt <= '0;
      now <= '0;
      p1_v <= 1'b0; p1_op <= OP_RD; p1_line <= '0; p1_id <= '0; p1_wd <= '0; p1_m <= '0; p1_t <= '0;
      p2_v <= 1'b0; p2_rd <= 1'b0; p2_wr <= 1'b0; p2_first <= 1'b0; p2_a <= '0; p2_wd <= '0;
      p2_k <= DK_POOL; p2_pi <= '0; p2_m <= '0; p2_qi <= '0;
      dq_v <= 1'b0; dq_k <= DK_POOL; dq_pi <= '0; dq_m <= '0; dq_qi <= '0;
    end else begin
      logic [DW:0]   qc;
      logic [DW-1:0] qt;
      qc = q_cnt; qt = q_tail;
      now <= now + 1;

      // downstream FIFO dequeue
      if (dn_req.valid && dn_rsp.gnt) begin q_head <= q_head + 1'b1; qc = qc - 1'b1; end

      // DRAM fill -> MSHR buffer
      if (dn_rsp.rvalid) begin
        m_data[dn_rsp.rid[MW-1:0]] <= dn_rsp.rdata;
        m_st[dn_rsp.rid[MW-1:0]]   <= M_FILLED;
      end

      // data array read result
      if (dq_v) begin
        unique case (dq_k)
          DK_POOL: begin p_data[dq_pi] <= d_q; p_dv[dq_pi] <= 1'b1; end
          DK_MSHR: begin m_data[dq_m] <= d_q; m_st[dq_m] <= M_RESP; end
          default: begin q_data[dq_qi] <= d_q; q_dv[dq_qi] <= 1'b1; end
        endcase
      end

      // P2
      dq_v <= p2_v && p2_rd && (p2_first || !p2_wr);
      dq_k <= p2_k; dq_pi <= p2_pi; dq_m <= p2_m; dq_qi <= p2_qi;
      if (p2_v && p2_rd && p2_wr && p2_first) p2_first <= 1'b0;
      if (p2_go) begin
        p2_v <= 1'b0;
      end

      // P1
      if (p1_go) begin
        logic [IW+WW-1:0] a;
        a = {s1, w1};
        p2_v <= 1'b0;
        p2_a <= a; p2_rd <= 1'b0; p2_wr <= 1'b0; p2_first <= 1'b0;
        p2_k <= DK_POOL; p2_m <= p1_m;
        unique case (p1_op)
          OP_RD: begin
            if (h1) begin
              p_v[p_free_i] <= 1'b1; p_dv[p_free_i] <= 1'b0; p_id[p_free_i] <= p1_id;
              p_rdy[p_free_i] <= p1_t + 64'(LAT);
              plru[s1] <= plru_touch(plru[s1], w1);
              p2_v <= 1'b1; p2_rd <= 1'b1; p2_k <= DK_POOL; p2_pi <= p_free_i;
            end else if (mh1) begin
              logic [NID-1:0] wm;
              wm = m_wait[mi1];
              if (r_mv && r_mi == mi1) wm[r_mid] = 1'b0;
              wm[p1_id] = 1'b1;
              m_wait[mi1] <= wm;
            end else begin
              logic [NID-1:0] wm0;
              wm0 = '0;
              wm0[p1_id] = 1'b1;
              m_st[m_free_i] <= M_WAIT; m_line[m_free_i] <= p1_line;
              m_wait[m_free_i] <= wm0;
              q_we[qt] <= 1'b0; q_dv[qt] <= 1'b1; q_id[qt] <= MID_W'(m_free_i); q_line[qt] <= p1_line;
              q_data[qt] <= '0; q_rdy[qt] <= p1_t + 64'(MISS_DLY);
              qt = qt + 1'b1; qc = qc + 1'b1;
            end
          end
          OP_WR: begin
            dirty[s1][w1] <= 1'b1;
            valid[s1][w1] <= 1'b1;
            plru[s1] <= plru_touch(plru[s1], w1);
            p2_v <= 1'b1; p2_wr <= 1'b1; p2_wd <= p1_wd;
            if (vwb1) begin
              q_we[qt] <= 1'b1; q_dv[qt] <= 1'b0; q_id[qt] <= '0; q_line[qt] <= {t_q[w1*TAGW +: TAGW], s1};
              q_rdy[qt] <= now;
              p2_rd <= 1'b1; p2_first <= 1'b1; p2_k <= DK_FIFO; p2_qi <= qt;
              qt = qt + 1'b1; qc = qc + 1'b1;
            end
          end
          default: begin                          // OP_IN
            plru[s1] <= plru_touch(plru[s1], w1);
            p2_v <= 1'b1;
            if (h1) begin
              // an L1 wrote the line back meanwhile: that copy is newer
              p2_rd <= 1'b1; p2_k <= DK_MSHR;
            end else begin
              valid[s1][w1] <= 1'b1;
              dirty[s1][w1] <= 1'b0;
              // the array write takes its data from p2_wd, so the MSHR can
              // start answering now
              p2_wr <= 1'b1; p2_wd <= m_data[p1_m];
              m_st[p1_m] <= M_RESP;
              if (vwb1) begin
                q_we[qt] <= 1'b1; q_dv[qt] <= 1'b0; q_id[qt] <= '0; q_line[qt] <= {t_q[w1*TAGW +: TAGW], s1};
                q_rdy[qt] <= now;
                p2_rd <= 1'b1; p2_first <= 1'b1; p2_k <= DK_FIFO; p2_qi <= qt;
                qt = qt + 1'b1; qc = qc + 1'b1;
              end
            end
          end
        endcase
      end

      // P0
      if (p1_go) p1_v <= 1'b0;
      if (in_go) begin
        p1_v <= 1'b1; p1_op <= OP_IN; p1_line <= m_line[in_m]; p1_m <= in_m; p1_t <= now;
        m_st[in_m] <= M_INST;
      end else if (u_gnt) begin
        p1_v <= 1'b1; p1_op <= up_req.we ? OP_WR : OP_RD; p1_line <= up_req.addr[55:6];
        p1_id <= up_req.id; p1_wd <= up_req.wdata; p1_t <= now;
      end

      // response to upstream
      if (r_mv) begin
        logic [NID-1:0] wm;
        wm = m_wait[r_mi];
        wm[r_mid] = 1'b0;
        if (!(p1_go && p1_op == OP_RD && !h1 && mh1 && mi1 == r_mi)) begin
          m_wait[r_mi] <= wm;
          if (wm == '0) m_st[r_mi] <= M_FREE;
        end
      end else if (r_pv) begin
        p_v[r_pi] <= 1'b0;
      end
      q_tail <= qt; q_cnt <= qc;
    end
  end

`ifdef KZ_TRACE
  always_ff @(posedge clk) if (rst_n) begin
    if (p1_go && p1_op == OP_RD) kz_stat(ST_L2_RD, 1);
    if (p1_go && p1_op == OP_RD && !h1 && !mh1) kz_stat(ST_L2_RD_MISS, 1);
    if (p1_go && p1_op == OP_RD && !h1 &&  mh1) kz_stat(ST_L2_RD_MERGE, 1);
    if (p1_go && p1_op == OP_WR) kz_stat(ST_L2_WR, 1);
    if (p1_go && p1_op == OP_WR && !h1) kz_stat(ST_L2_WR_MISS, 1);
  end
`endif
`ifdef KZ_ASSERT
  always_ff @(posedge clk) if (rst_n) begin
    for (int i = 0; i < NM; i++)
      for (int j = i + 1; j < NM; j++)
        assert (m_st[i] == M_FREE || m_st[j] == M_FREE || m_line[i] != m_line[j])
          else $error("l2: MSHR %0d and %0d both hold line %h", i, j, m_line[i]);
  end
`endif
endmodule
