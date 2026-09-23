// ============================================================================
// L1 data cache: 16 KiB, 4-way, 64 B lines, write-back / write-allocate,
// physically indexed and tagged (the LSU translates before accessing),
// tree pseudo-LRU replacement.
//
// Non-blocking: up to NM line misses are tracked by MSHRs.  A miss allocates
// an MSHR (or matches the one already fetching that line); the line comes
// back into the MSHR buffer, is broadcast on the fill bus (parked loads in
// the LSU pick their dword from it) and is installed into the array one line
// per cycle.  The victim is chosen at install time; a dirty victim goes into
// a writeback buffer that always has priority over new reads on the memory
// port, so a later miss to that line can never overtake its writeback.
//
// Ports (combinational lookups on flop arrays):
//   * ld  : load lookup.  Hit if the line is in the array, in a filled MSHR
//           buffer, or arriving on the fill bus this cycle.  On a miss the
//           port reports the MSHR tracking the line (new or existing).
//   * ptw : 8-byte read for the page-table walker (req/gnt/rvalid)
//   * st  : byte-masked write (store drain / AMO / SC); done on an array hit
//   * pf  : prefetch a line (dropped if present or already being fetched)
//   * flush (fence.i): write back all dirty lines
// ============================================================================
module kz_dcache
  import kz_pkg::*;
#(
  parameter int SETS = 64,
  parameter int WAYS = 4,
  parameter int NM   = DC_MSHR,
  parameter int NWB  = 2           // writeback buffer entries
) (
  input  logic         clk,
  input  logic         rst_n,
  // load port
  input  logic         ld_req,
  input  logic [55:0]  ld_addr,
  output logic         ld_hit,
  output logic [63:0]  ld_data,
  output logic         ld_mshr_v,     // miss is tracked by MSHR ld_mshr
  output logic [$clog2(DC_MSHR)-1:0] ld_mshr,
  output logic         ld_mshr_new,   // ... which was allocated by this access
  output logic         ld_mshr_pf,    // ... which was allocated by a prefetch
  // fill bus (to parked loads)
  output logic         fill_v,
  output logic [$clog2(DC_MSHR)-1:0] fill_id,
  output logic [511:0] fill_data,
  // ptw port
  input  logic         ptw_req,
  input  logic [55:0]  ptw_addr,
  output logic         ptw_gnt,
  output logic         ptw_rvalid,
  output logic [63:0]  ptw_rdata,
  // store port
  input  dc_st_req_t   st,
  output logic         st_done,
  // prefetch port
  input  logic         pf_req,
  input  logic [49:0]  pf_line,
  output logic         pf_gnt,
  // flush
  input  logic         flush_req,
  output logic         flush_done,
  // memory
  output line_req_t    mem_req,
  input  line_rsp_t    mem_rsp
);
`ifdef KZ_TRACE
  import "DPI-C" function void kz_stat(input int id, input int n);
`endif
  localparam int IW   = $clog2(SETS);
  localparam int WW   = $clog2(WAYS);
  localparam int TAGW = 50 - IW;
  localparam int MW   = $clog2(NM);
  localparam int BW   = $clog2(NWB);

  typedef logic [49:0] line_t;
  function automatic logic [IW-1:0]   set_of(input line_t l); return l[IW-1:0]; endfunction
  function automatic logic [TAGW-1:0] tag_of(input line_t l); return l[49 -: TAGW]; endfunction

  // ---------------------------------------------------------------- arrays
  logic [TAGW-1:0] tag   [SETS][WAYS];
  logic            valid [SETS][WAYS];
  logic            dirty [SETS][WAYS];
  logic            pfb   [SETS][WAYS];     // brought in by a prefetch, not yet used
  logic [63:0]     data  [SETS][WAYS][8];
  logic [WAYS-2:0] plru  [SETS];

  function automatic logic [WW-1:0] plru_victim(input logic [WAYS-2:0] t);
    int n;
    logic [WW-1:0] w;
    n = 0; w = '0;
    for (int l = 0; l < WW; l++) begin
      w = (w << 1) | WW'(t[n]);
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
      r[n] = !b;
      n = 2 * n + 1 + int'(b);
    end
    return r;
  endfunction

  // ---------------------------------------------------------------- MSHRs / WBB
  typedef enum logic [1:0] { M_FREE, M_REQ, M_WAIT, M_FILLED } ms_e;
  ms_e          m_st   [NM];
  line_t        m_line [NM];
  logic         m_pf   [NM];
  logic [511:0] m_data [NM];

  line_t        b_line [NWB];
  logic [511:0] b_data [NWB];
  logic [BW-1:0] b_head, b_tail;
  logic [BW:0]  b_cnt;

  // ---------------------------------------------------------------- lookups
  line_t ld_l, pt_l, st_l;
  assign ld_l = ld_addr[55:6];
  assign pt_l = ptw_addr[55:6];
  assign st_l = st.addr[55:6];

  logic          ld_h, pt_h, st_h, pf_h;
  logic [WW-1:0] ld_w, pt_w, st_w, pf_w;
  logic          ld_mh, pt_mh, st_mh, pf_mh;
  logic [MW-1:0] ld_mi, pt_mi, st_mi, pf_mi;
  always_comb begin
    ld_h = 1'b0; pt_h = 1'b0; st_h = 1'b0; pf_h = 1'b0;
    ld_w = '0;   pt_w = '0;   st_w = '0;   pf_w = '0;
    for (int w = 0; w < WAYS; w++) begin
      if (valid[set_of(ld_l)][w]    && tag[set_of(ld_l)][w]    == tag_of(ld_l))    begin ld_h = 1'b1; ld_w = WW'(w); end
      if (valid[set_of(pt_l)][w]    && tag[set_of(pt_l)][w]    == tag_of(pt_l))    begin pt_h = 1'b1; pt_w = WW'(w); end
      if (valid[set_of(st_l)][w]    && tag[set_of(st_l)][w]    == tag_of(st_l))    begin st_h = 1'b1; st_w = WW'(w); end
      if (valid[set_of(pf_line)][w] && tag[set_of(pf_line)][w] == tag_of(pf_line)) begin pf_h = 1'b1; pf_w = WW'(w); end
    end
    ld_mh = 1'b0; pt_mh = 1'b0; st_mh = 1'b0; pf_mh = 1'b0;
    ld_mi = '0;   pt_mi = '0;   st_mi = '0;   pf_mi = '0;
    for (int i = 0; i < NM; i++) if (m_st[i] != M_FREE) begin
      if (m_line[i] == ld_l)    begin ld_mh = 1'b1; ld_mi = MW'(i); end
      if (m_line[i] == pt_l)    begin pt_mh = 1'b1; pt_mi = MW'(i); end
      if (m_line[i] == st_l)    begin st_mh = 1'b1; st_mi = MW'(i); end
      if (m_line[i] == pf_line) begin pf_mh = 1'b1; pf_mi = MW'(i); end
    end
  end

  // free MSHRs
  logic          m_free_v;
  logic [MW-1:0] m_free_i;
  logic [MW:0]   m_nfree;
  always_comb begin
    m_free_v = 1'b0; m_free_i = '0; m_nfree = '0;
    for (int i = NM - 1; i >= 0; i--) if (m_st[i] == M_FREE) begin m_free_v = 1'b1; m_free_i = MW'(i); m_nfree = m_nfree + 1'b1; end
  end

  // fill bus: a memory response lands in its MSHR buffer this cycle
  assign fill_v    = mem_rsp.rvalid;
  assign fill_id   = mem_rsp.rid[MW-1:0];
  assign fill_data = mem_rsp.rdata;

  // ---------------------------------------------------------------- flush FSM
  typedef enum logic [1:0] { F_IDLE, F_DRAIN, F_SCAN, F_WB } fs_e;
  fs_e            f_st;
  logic [IW+WW:0] fl_idx;
  logic [IW-1:0]  fl_set;
  logic [WW-1:0]  fl_way;
  assign fl_set = fl_idx[WW +: IW];
  assign fl_way = fl_idx[WW-1:0];
  logic quiet;          // no miss activity at all
  always_comb begin
    quiet = (b_cnt == 0);
    for (int i = 0; i < NM; i++) if (m_st[i] != M_FREE) quiet = 1'b0;
  end
  assign flush_done = (f_st == F_SCAN) && fl_idx[IW+WW];
  logic no_alloc;       // no new misses while flushing
  assign no_alloc = flush_req || (f_st != F_IDLE);

  // ---------------------------------------------------------------- install (one filled MSHR per cycle)
  logic          in_v, in_go;
  logic [MW-1:0] in_m;
  logic [IW-1:0] in_set;
  logic [WW-1:0] in_way;
  logic          in_wb;
  always_comb begin
    logic f;
    in_v = 1'b0; in_m = '0;
    for (int i = NM - 1; i >= 0; i--) if (m_st[i] == M_FILLED) begin in_v = 1'b1; in_m = MW'(i); end
    in_set = set_of(m_line[in_m]);
    f = 1'b0; in_way = plru_victim(plru[in_set]);
    for (int w = 0; w < WAYS; w++) if (!f && !valid[in_set][w]) begin f = 1'b1; in_way = WW'(w); end
    in_wb = valid[in_set][in_way] && dirty[in_set][in_way];
    in_go = in_v && (!in_wb || b_cnt < NWB);
  end

  // ---------------------------------------------------------------- load port
  logic ld_fill_now;        // matching MSHR receives its data this cycle
  always_comb begin
    ld_fill_now = ld_mh && m_st[ld_mi] == M_WAIT && fill_v && fill_id == ld_mi;
    ld_hit  = 1'b0;
    ld_data = data[set_of(ld_l)][ld_w][ld_addr[5:3]];
    if (ld_req) begin
      if (ld_h) ld_hit = 1'b1;
      else if (ld_mh && m_st[ld_mi] == M_FILLED) begin
        ld_hit = 1'b1; ld_data = m_data[ld_mi][ld_addr[5:3]*64 +: 64];
      end else if (ld_fill_now) begin
        ld_hit = 1'b1; ld_data = fill_data[ld_addr[5:3]*64 +: 64];
      end
    end
  end
  logic ld_alloc;
  assign ld_alloc = ld_req && !ld_h && !ld_mh && m_free_v && !no_alloc;
  always_comb begin
    ld_mshr_v   = ld_req && !ld_hit && (ld_mh || ld_alloc);
    ld_mshr     = ld_mh ? ld_mi : m_free_i;
    ld_mshr_new = ld_alloc;
    ld_mshr_pf  = ld_mh && m_pf[ld_mi];
  end

  // ---------------------------------------------------------------- ptw / store / prefetch
  logic pt_alloc, st_alloc, pf_alloc;
  assign ptw_gnt  = ptw_req && pt_h && !ld_req;
  assign pt_alloc = ptw_req && !ld_req && !pt_h && !pt_mh && m_free_v && !no_alloc;

  // a store must not race the install for the same set (the victim could be its line)
  assign st_done  = st.valid && st_h && !(in_go && in_set == set_of(st_l)) && f_st == F_IDLE && !flush_req;
  assign st_alloc = st.valid && !st_h && !st_mh && m_free_v && !ld_alloc && !pt_alloc && !no_alloc;

  logic [63:0] st_merged;
  always_comb begin
    st_merged = data[set_of(st_l)][st_w][st.addr[5:3]];
    for (int b = 0; b < 8; b++) if (st.mask[b]) st_merged[b*8 +: 8] = st.data[b*8 +: 8];
  end

  // prefetches keep two MSHRs free for demand misses
  assign pf_alloc = pf_req && !pf_h && !pf_mh && (m_nfree > 2) && !ld_alloc && !pt_alloc && !st_alloc && !no_alloc;
  assign pf_gnt   = pf_req && (pf_h || pf_mh || pf_alloc);

  // ---------------------------------------------------------------- memory port
  logic          rq_v;
  logic [MW-1:0] rq_i;
  always_comb begin
    rq_v = 1'b0; rq_i = '0;
    for (int i = NM - 1; i >= 0; i--) if (m_st[i] == M_REQ) begin rq_v = 1'b1; rq_i = MW'(i); end
  end
  logic mem_is_wb, mem_is_fl, mem_is_rd;
  always_comb begin
    mem_req = '0;
    mem_is_wb = 1'b0; mem_is_fl = 1'b0; mem_is_rd = 1'b0;
    if (b_cnt != 0) begin
      mem_is_wb = 1'b1;
      mem_req.valid = 1'b1; mem_req.we = 1'b1;
      mem_req.addr  = {b_line[b_head], 6'd0};
      mem_req.wdata = b_data[b_head];
    end else if (f_st == F_WB) begin
      mem_is_fl = 1'b1;
      mem_req.valid = 1'b1; mem_req.we = 1'b1;
      mem_req.addr  = {tag[fl_set][fl_way], fl_set, 6'd0};
      for (int i = 0; i < 8; i++) mem_req.wdata[i*64 +: 64] = data[fl_set][fl_way][i];
    end else if (rq_v) begin
      mem_is_rd = 1'b1;
      mem_req.valid = 1'b1; mem_req.we = 1'b0;
      mem_req.id    = MID_DC | MID_W'(rq_i);
      mem_req.addr  = {m_line[rq_i], 6'd0};
    end
  end

  // ---------------------------------------------------------------- sequential
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int s = 0; s < SETS; s++) begin
        plru[s] <= '0;
        for (int w = 0; w < WAYS; w++) begin
          valid[s][w] <= 1'b0; dirty[s][w] <= 1'b0; pfb[s][w] <= 1'b0; tag[s][w] <= '0;
          for (int i = 0; i < 8; i++) data[s][w][i] <= '0;
        end
      end
      for (int i = 0; i < NM; i++) begin m_st[i] <= M_FREE; m_line[i] <= '0; m_pf[i] <= 1'b0; end
      b_head <= '0; b_tail <= '0; b_cnt <= '0;
      f_st <= F_IDLE; fl_idx <= '0;
      ptw_rvalid <= 1'b0; ptw_rdata <= '0;
    end else begin
      logic [BW:0]   bc;
      logic [BW-1:0] bt;
      bc = b_cnt; bt = b_tail;

      ptw_rvalid <= ptw_gnt;
      ptw_rdata  <= data[set_of(pt_l)][pt_w][ptw_addr[5:3]];

      // store hit
      if (st_done) begin
        data[set_of(st_l)][st_w][st.addr[5:3]] <= st_merged;
        dirty[set_of(st_l)][st_w] <= 1'b1;
        pfb[set_of(st_l)][st_w] <= 1'b0;
      end
      // load hit: replacement + prefetch usefulness
      if (ld_req && ld_h) begin
        if (!(in_go && in_set == set_of(ld_l))) plru[set_of(ld_l)] <= plru_touch(plru[set_of(ld_l)], ld_w);
        pfb[set_of(ld_l)][ld_w] <= 1'b0;
      end

      // memory port
      if (mem_rsp.gnt) begin
        if (mem_is_wb) begin b_head <= b_head + 1'b1; bc = bc - 1'b1; end
        if (mem_is_rd) m_st[rq_i] <= M_WAIT;
      end
      // fill
      if (fill_v) begin
        m_data[fill_id] <= fill_data;
        m_st[fill_id]   <= M_FILLED;
      end
      // install
      if (in_go) begin
        if (in_wb) begin
          b_line[bt] <= {tag[in_set][in_way], in_set};
          b_data[bt] <= {data[in_set][in_way][7], data[in_set][in_way][6], data[in_set][in_way][5],
                         data[in_set][in_way][4], data[in_set][in_way][3], data[in_set][in_way][2],
                         data[in_set][in_way][1], data[in_set][in_way][0]};
          bt = bt + 1'b1; bc = bc + 1'b1;
        end
        for (int i = 0; i < 8; i++) data[in_set][in_way][i] <= m_data[in_m][i*64 +: 64];
        tag  [in_set][in_way] <= tag_of(m_line[in_m]);
        valid[in_set][in_way] <= 1'b1;
        dirty[in_set][in_way] <= 1'b0;
        pfb  [in_set][in_way] <= m_pf[in_m];
        plru [in_set] <= plru_touch(plru[in_set], in_way);
        m_st[in_m] <= M_FREE;
      end
      // allocation (at most one per cycle)
      if (ld_alloc || pt_alloc || st_alloc || pf_alloc) begin
        m_st[m_free_i]   <= M_REQ;
        m_line[m_free_i] <= ld_alloc ? ld_l : (pt_alloc ? pt_l : (st_alloc ? st_l : pf_line));
        m_pf[m_free_i]   <= pf_alloc;
      end
      // a demand access to a line being prefetched makes it a demand line
      if (ld_req && ld_mh && m_pf[ld_mi] && !(in_go && in_m == ld_mi)) m_pf[ld_mi] <= 1'b0;
      b_tail <= bt; b_cnt <= bc;

      // flush FSM
      unique case (f_st)
        F_IDLE:  if (flush_req) begin f_st <= F_DRAIN; fl_idx <= '0; end
        F_DRAIN: if (quiet) f_st <= F_SCAN;
        F_SCAN: begin
          if (fl_idx[IW+WW]) f_st <= F_IDLE;
          else if (valid[fl_set][fl_way] && dirty[fl_set][fl_way]) f_st <= F_WB;
          else fl_idx <= fl_idx + 1'b1;
        end
        F_WB: if (mem_rsp.gnt && mem_is_fl) begin
          dirty[fl_set][fl_way] <= 1'b0;
          fl_idx <= fl_idx + 1'b1;
          f_st <= F_SCAN;
        end
        default: f_st <= F_IDLE;
      endcase
    end
  end

`ifdef KZ_TRACE
  always_ff @(posedge clk) if (rst_n) begin
    if (pt_alloc) kz_stat(ST_DC_PTW_MISS, 1);
    if (st_alloc) kz_stat(ST_DC_ST_MISS, 1);
    if (pf_alloc) kz_stat(ST_PF_ISSUE, 1);
    if (mem_rsp.gnt && (mem_is_wb || mem_is_fl)) kz_stat(ST_DC_WB, 1);
    if (ld_req && ld_h && pfb[set_of(ld_l)][ld_w]) kz_stat(ST_PF_USEFUL, 1);
    if (st_done && pfb[set_of(st_l)][st_w]) kz_stat(ST_PF_USEFUL, 1);
  end
`endif
endmodule
