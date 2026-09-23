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
// Hit data is captured when the request is accepted and sits in a response
// pool until its latency has elapsed; missed lines wait in their MSHR, are
// installed one per cycle, and are then returned to every merged requester.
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

  // ---------------------------------------------------------------- arrays
  logic [TAGW-1:0] tag   [SETS][WAYS];
  logic            valid [SETS][WAYS];
  logic            dirty [SETS][WAYS];
  logic [511:0]    data  [SETS][WAYS];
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
  function automatic logic [WW-1:0] pick_victim(input logic [IW-1:0] s);
    logic [WW-1:0] v;
    logic f;
    f = 1'b0; v = plru_victim(plru[s]);
    for (int w = 0; w < WAYS; w++) if (!f && !valid[s][w]) begin f = 1'b1; v = WW'(w); end
    return v;
  endfunction

  // ---------------------------------------------------------------- state
  typedef enum logic [1:0] { M_FREE, M_WAIT, M_FILLED, M_RESP } ms_e;
  ms_e              m_st   [NM];
  line_t            m_line [NM];
  logic [511:0]     m_data [NM];
  logic [NID-1:0]   m_wait [NM];

  logic             p_v    [NP];
  logic [MID_W-1:0] p_id   [NP];
  logic [511:0]     p_data [NP];
  logic [63:0]      p_rdy  [NP];

  logic             q_we   [DQ];
  logic [MID_W-1:0] q_id   [DQ];
  line_t            q_line [DQ];
  logic [511:0]     q_data [DQ];
  logic [63:0]      q_rdy  [DQ];
  logic [DW-1:0]    q_head, q_tail;
  logic [DW:0]      q_cnt;

  logic [63:0]      now;

  // ---------------------------------------------------------------- install (one filled MSHR per cycle)
  logic          in_v;
  logic [MW-1:0] in_m;
  logic [IW-1:0] in_set;
  logic          in_hit;
  logic [WW-1:0] in_way;
  logic          in_wb;           // victim needs a writeback
  always_comb begin
    in_v = 1'b0; in_m = '0;
    for (int i = NM - 1; i >= 0; i--) if (m_st[i] == M_FILLED) begin in_v = 1'b1; in_m = MW'(i); end
    in_set = set_of(m_line[in_m]);
    in_hit = 1'b0; in_way = '0;
    for (int w = 0; w < WAYS; w++)
      if (valid[in_set][w] && tag[in_set][w] == tag_of(m_line[in_m])) begin in_hit = 1'b1; in_way = WW'(w); end
    if (!in_hit) in_way = pick_victim(in_set);
    in_wb = !in_hit && valid[in_set][in_way] && dirty[in_set][in_way];
  end

  // ---------------------------------------------------------------- upstream lookup
  line_t         u_line;
  logic [IW-1:0] u_set;
  logic          u_hit;
  logic [WW-1:0] u_way;
  logic          u_mhit;          // matching MSHR (secondary miss)
  logic [MW-1:0] u_mi;
  logic          m_free_v;
  logic [MW-1:0] m_free_i;
  logic          p_free_v;
  logic [PW-1:0] p_free_i;
  logic [WW-1:0] u_vict;
  logic          u_vwb;
  always_comb begin
    u_line = up_req.addr[55:6];
    u_set  = set_of(u_line);
    u_hit = 1'b0; u_way = '0;
    for (int w = 0; w < WAYS; w++)
      if (valid[u_set][w] && tag[u_set][w] == tag_of(u_line)) begin u_hit = 1'b1; u_way = WW'(w); end
    u_mhit = 1'b0; u_mi = '0;
    for (int i = 0; i < NM; i++) if (m_st[i] != M_FREE && m_line[i] == u_line) begin u_mhit = 1'b1; u_mi = MW'(i); end
    m_free_v = 1'b0; m_free_i = '0;
    for (int i = NM - 1; i >= 0; i--) if (m_st[i] == M_FREE) begin m_free_v = 1'b1; m_free_i = MW'(i); end
    p_free_v = 1'b0; p_free_i = '0;
    for (int i = NP - 1; i >= 0; i--) if (!p_v[i]) begin p_free_v = 1'b1; p_free_i = PW'(i); end
    u_vict = pick_victim(u_set);
    u_vwb  = valid[u_set][u_vict] && dirty[u_set][u_vict];
  end

  // DRAM FIFO space: the install may push one writeback, the upstream one entry
  logic [DW:0] q_space;
  assign q_space = (DW+1)'(DQ) - q_cnt;

  logic in_go;         // install happens this cycle
  assign in_go = in_v && (!in_wb || q_space != 0);

  // upstream accept
  logic u_rd_hit, u_rd_merge, u_rd_miss, u_wr_hit, u_wr_miss, u_gnt;
  always_comb begin
    logic conflict, room;
    conflict = in_go && (in_set == u_set);       // do not race the install for a way
    room = (q_space > (in_go && in_wb ? 1 : 0));  // one FIFO slot left for this request
    u_rd_hit = 1'b0; u_rd_merge = 1'b0; u_rd_miss = 1'b0; u_wr_hit = 1'b0; u_wr_miss = 1'b0;
    if (up_req.valid && !conflict) begin
      if (!up_req.we) begin
        if (u_hit)        u_rd_hit   = p_free_v;
        else if (u_mhit)  u_rd_merge = 1'b1;
        else              u_rd_miss  = m_free_v && room;
      end else begin
        if (u_hit)        u_wr_hit   = 1'b1;
        else              u_wr_miss  = !u_vwb || room;
      end
    end
    u_gnt = u_rd_hit || u_rd_merge || u_rd_miss || u_wr_hit || u_wr_miss;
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
      if (p_v[i] && p_rdy[i] <= now && (!r_pv || p_rdy[i] < p_rdy[r_pi])) begin r_pv = 1'b1; r_pi = PW'(i); end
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
    if (q_cnt != 0 && q_rdy[q_head] <= now) begin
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
      for (int i = 0; i < NP; i++) p_v[i] <= 1'b0;
      q_head <= '0; q_tail <= '0; q_cnt <= '0;
      now <= '0;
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

      // install one filled line
      if (in_go) begin
        if (in_hit) begin
          // the line was written (allocated) by an L1 writeback meanwhile: it is newer
          m_data[in_m] <= data[in_set][in_way];
        end else begin
          if (in_wb) begin
            q_we[qt] <= 1'b1; q_id[qt] <= '0; q_line[qt] <= {tag[in_set][in_way], in_set};
            q_data[qt] <= data[in_set][in_way]; q_rdy[qt] <= now;
            qt = qt + 1'b1; qc = qc + 1'b1;
          end
          data [in_set][in_way] <= m_data[in_m];
          tag  [in_set][in_way] <= tag_of(m_line[in_m]);
          valid[in_set][in_way] <= 1'b1;
          dirty[in_set][in_way] <= 1'b0;
        end
        plru[in_set] <= plru_touch(plru[in_set], in_way);
        m_st[in_m] <= M_RESP;
      end

      // response to upstream
      if (r_mv) begin
        logic [NID-1:0] wm;
        wm = m_wait[r_mi];
        wm[r_mid] = 1'b0;
        m_wait[r_mi] <= wm;
        if (wm == '0 && !(u_rd_merge && u_mi == r_mi)) m_st[r_mi] <= M_FREE;
      end else if (r_pv) begin
        p_v[r_pi] <= 1'b0;
      end

      // upstream request
      if (u_rd_hit) begin
        p_v[p_free_i] <= 1'b1; p_id[p_free_i] <= up_req.id; p_data[p_free_i] <= data[u_set][u_way];
        p_rdy[p_free_i] <= now + 64'(LAT);
        if (!(in_go && in_set == u_set)) plru[u_set] <= plru_touch(plru[u_set], u_way);
      end
      if (u_rd_merge) begin
        logic [NID-1:0] wm;
        wm = m_wait[u_mi];
        if (r_mv && r_mi == u_mi) wm[r_mid] = 1'b0;
        wm[up_req.id] = 1'b1;
        m_wait[u_mi] <= wm;
      end
      if (u_rd_miss) begin
        logic [NID-1:0] wm0;
        wm0 = '0;
        wm0[up_req.id] = 1'b1;
        m_st[m_free_i] <= M_WAIT; m_line[m_free_i] <= u_line;
        m_wait[m_free_i] <= wm0;
        q_we[qt] <= 1'b0; q_id[qt] <= MID_W'(m_free_i); q_line[qt] <= u_line; q_data[qt] <= '0;
        q_rdy[qt] <= now + 64'(MISS_DLY);
        qt = qt + 1'b1; qc = qc + 1'b1;
      end
      if (u_wr_hit) begin
        data[u_set][u_way] <= up_req.wdata;
        dirty[u_set][u_way] <= 1'b1;
        plru[u_set] <= plru_touch(plru[u_set], u_way);
      end
      if (u_wr_miss) begin
        if (u_vwb) begin
          q_we[qt] <= 1'b1; q_id[qt] <= '0; q_line[qt] <= {tag[u_set][u_vict], u_set};
          q_data[qt] <= data[u_set][u_vict]; q_rdy[qt] <= now;
          qt = qt + 1'b1; qc = qc + 1'b1;
        end
        data [u_set][u_vict] <= up_req.wdata;
        tag  [u_set][u_vict] <= tag_of(u_line);
        valid[u_set][u_vict] <= 1'b1;
        dirty[u_set][u_vict] <= 1'b1;
        plru[u_set] <= plru_touch(plru[u_set], u_vict);
      end
      q_tail <= qt; q_cnt <= qc;
    end
  end

`ifdef KZ_TRACE
  always_ff @(posedge clk) if (rst_n) begin
    if (u_rd_hit || u_rd_merge || u_rd_miss) kz_stat(ST_L2_RD, 1);
    if (u_rd_miss)  kz_stat(ST_L2_RD_MISS, 1);
    if (u_rd_merge) kz_stat(ST_L2_RD_MERGE, 1);
    if (u_wr_hit || u_wr_miss) kz_stat(ST_L2_WR, 1);
    if (u_wr_miss)  kz_stat(ST_L2_WR_MISS, 1);
  end
`endif
endmodule
