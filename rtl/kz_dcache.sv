// ============================================================================
// L1 data cache on single-port SRAMs: 16 KiB, 4-way, 64 B lines,
// write-back / write-allocate, tree pseudo-LRU, non-blocking (NM MSHRs).
//
// Arrays (kz_sram_sp):
//   tag  : SETS x (WAYS * TAGW), one write slice per way
//   tag2 : a second copy of the tags, written together with the first; store
//          tag checks and prefetch presence checks read it, so they never
//          take a cycle away from loads
//   data : 8 banks, one per dword of the line; bank b holds dword b of all
//          ways of a set (SETS x WAYS*64 bit, byte-write slices)
// One operation per cycle, except that a store write (its way comes from the
// way cache, so it needs no tag read) is issued together with a load or
// page-walker read that uses a different data bank.
// valid / dirty / prefetched / PLRU state is kept in flops (fence.i-style
// flash operations and single-cycle victim choice need it).  The index is
// address bits [11:6], inside the 4 KiB page, so a load can start its array
// read from the virtual address before translation.
//
// Main operation (tag + data banks), fixed priority:
//   1. install, second half      write tag + line of a filled MSHR (after the
//                                victim was read out in the first half)
//   2. install                   clean victim: single write; dirty victim:
//                                read it now (first half), write next cycle
//   3. fence.i flush read        read a dirty line into the writeback buffer
//   4. page-table-walker read    tag + one bank, response next cycle
//   5. M/A-stage load read       slow path (the R-stage read was not granted)
//   6. urgent store write        a store that waited 8 cycles / a filling STQ
//   7. R-stage load read         from the virtual index (fast path)
//   8. store write               the line's way is known from the way cache
// Alongside: a store write to another bank than a load / walker read, and a
// tag2 operation (store tag check, then prefetch presence check) in any
// cycle without an install.
//
// Load responses: the cycle after a load read, the LSU supplies the load's
// physical address (rsp_pa) and gets hit / data / MSHR tracking back.  A
// response is "fresh" information: only then may a miss allocate an MSHR
// (nothing else can install that line without an MSHR we would match).
// A second, purely combinational port (wt_*) lets a waiting load pick its
// line from a filled MSHR buffer or the fill bus without an array access.
//
// Way cache: 2 entries of (line, way) learnt from hits; a store to such a
// line writes directly.  Any install into the set drops the entries of that
// set, so a stale way is never used.
//
// Coherence (COH, multicore; plans/tr/multicore.md "M3.3"): MESI lines
// (valid + perm_t (E/M) + dirty (M)) on the A..E channels.  Loads hit in
// S/E/M; stores write only lines with T, which the way cache guarantees (it
// learns only T lines and forgets a line a probe takes away).  A store to an
// S line opens a BtoT MSHR (the line stays in the array).  Evictions send
// Release / ReleaseData, held until the ReleaseAck.  Probes are answered by
// a probe unit (MSHR / WBB match, else a tag2 check and, for a dirty line, a
// whole-line read); stores and installs wait while a probe is processed.
// The GrantAck is sent when the line is installed.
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
  // load array reads
  input  logic         rq_r_v,        // R stage: speculative, from the virtual index
  input  logic [11:3]  rq_r_idx,
  output logic         rq_r_gnt,
  input  logic         rq_m_v,        // M stage retry
  input  logic [11:3]  rq_m_idx,
  output logic         rq_m_gnt,
  // load response (cycle after a granted load read)
  output logic         rsp_v,
  output logic         rsp_m,         // 1: it was the M-stage read, 0: the R-stage read
  input  logic         rsp_pa_ok,     // the owner has a valid, cacheable physical address
  input  logic [55:0]  rsp_pa,
  output logic         rsp_hit,       // array hit, or line in a filled MSHR / on the fill bus
  output logic [63:0]  rsp_data,
  output logic         rsp_mshr_v,    // miss tracked by MSHR rsp_mshr (merged or new)
  output logic [$clog2(DC_MSHR)-1:0] rsp_mshr,
  output logic         rsp_new,       // ... newly allocated
  output logic         rsp_pf,        // ... which was a prefetch
  // wait port: a load that tracks MSHR wt_mshr looks for its line
  input  logic         wt_req,
  input  logic [55:0]  wt_addr,
  output logic         wt_hit,
  output logic [63:0]  wt_data,
  output logic         wt_gone,       // no MSHR holds the line any more: read the array again
  output logic [$clog2(DC_MSHR)-1:0] wt_mshr,   // the MSHR holding it
  // fill bus (to parked loads)
  output logic         fill_v,
  output logic [$clog2(DC_MSHR)-1:0] fill_id,
  output logic [511:0] fill_data,
  // ptw port (req/gnt, then rvalid with the dword)
  input  logic         ptw_req,
  input  logic [55:0]  ptw_addr,
  output logic         ptw_gnt,
  output logic         ptw_rvalid,
  output logic [63:0]  ptw_rdata,
  // store port (STQ drain / AMO / SC); done when the write is issued
  input  dc_st_req_t   st,
  input  logic         st_urgent,     // the STQ is filling up (or an op waits for it to drain)
  output logic         st_done,
  output logic         st_done_m,    // st_done for an M-stage SC / AMO write (st.m_op)
  input  logic         lk_clr,       // COH: release the AMO / SC line lock
  output logic         lost_v,       // COH: a line lost T (probe) ...
  output logic [49:0]  lost_line,
  output logic         lost2_v,      // ... or was evicted (LR reservations)
  output logic [49:0]  lost2_line,
  // prefetch port
  input  logic         pf_req,
  input  logic [49:0]  pf_line,
  output logic         pf_gnt,
  // flush (fence.i)
  input  logic         flush_req,
  output logic         flush_done,
  // memory (single hart: line requests)
  output line_req_t    mem_req,
  input  line_rsp_t    mem_rsp,
  // coherence channels (COH = NUM_HARTS > 1: used instead of mem_req / mem_rsp)
  output coh_a_t       coh_a,
  input  logic         coh_a_rdy,
  input  coh_b_t       coh_b,
  output logic         coh_b_rdy,
  output coh_c_t       coh_c,
  input  logic         coh_c_rdy,
  input  coh_d_t       coh_d,
  output logic         coh_d_rdy,
  output coh_e_t       coh_e,
  input  logic         coh_e_rdy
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

  // ---------------------------------------------------------------- flop state
  logic            valid [SETS][WAYS];
  logic            dirty [SETS][WAYS];
  logic            pfb   [SETS][WAYS];     // brought in by a prefetch, not yet used
  logic            perm_t[SETS][WAYS];     // COH: T permission (E or M)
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

  // ---------------------------------------------------------------- SRAM arrays
  logic                   a_en, a_we;          // this cycle's array operation
  logic                   a_twe;               // tag write (installs only)
  logic                   a_dat;               // data arrays take part
  logic [IW-1:0]          a_set;
  logic [WAYS-1:0]        a_wway;              // way written
  logic [WAYS*TAGW-1:0]   a_wtag;
  localparam int NBK = 8;                      // data banks (one per dword)
  logic                   bk_en [NBK], bk_we [NBK];
  logic [WAYS*64-1:0]     bk_wd [NBK];
  logic [WAYS*8-1:0]      bk_wm [NBK];
  logic [WAYS*64-1:0]     bk_q  [NBK];
  logic [WAYS*TAGW-1:0]   t_q;                 // tag SRAM output
  logic [511:0]           d_q [WAYS];          // data outputs, viewed as lines per way

  kz_sram_sp #(.DEPTH(SETS), .WIDTH(WAYS * TAGW), .NSLICE(WAYS)) u_tag (
    .clk, .en(a_en && (!a_we || a_twe)), .we(a_twe), .addr(a_set), .wdata(a_wtag), .wmask(a_wway), .rdata(t_q)
  );
  // second tag copy (store / prefetch checks)
  logic                 t2_en;
  logic [IW-1:0]        t2_set;
  logic [WAYS*TAGW-1:0] t2_q;
  kz_sram_sp #(.DEPTH(SETS), .WIDTH(WAYS * TAGW), .NSLICE(WAYS)) u_tag2 (
    .clk, .en(t2_en || a_twe), .we(a_twe), .addr(a_twe ? a_set : t2_set), .wdata(a_wtag), .wmask(a_wway), .rdata(t2_q)
  );
  logic [IW-1:0] bk_set [NBK];
  for (genvar b = 0; b < NBK; b++) begin : g_bank
    kz_sram_sp #(.DEPTH(SETS), .WIDTH(WAYS * 64), .NSLICE(WAYS * 8)) u_data (
      .clk, .en(bk_en[b]), .we(bk_we[b]), .addr(bk_set[b]),
      .wdata(bk_wd[b]), .wmask(bk_wm[b]), .rdata(bk_q[b])
    );
  end
  always_comb
    for (int w = 0; w < WAYS; w++)
      for (int b = 0; b < NBK; b++) d_q[w][b*64 +: 64] = bk_q[b][w*64 +: 64];

  // ---------------------------------------------------------------- MSHRs / WBB
  typedef enum logic [1:0] { M_FREE, M_REQ, M_WAIT, M_FILLED } ms_e;
  ms_e          m_st   [NM];
  line_t        m_line [NM];
  logic         m_pf   [NM];
  logic [511:0] m_data [NM];
  // COH: acquire type, granted permission, upgrade bookkeeping
  a_op_e         m_op    [NM];
  logic          m_tot   [NM];             // granted T
  logic          m_nodat [NM];             // Grant without data (upgrade in place)
  logic          m_lost  [NM];             // BtoT whose S copy a probe took
  logic [WW-1:0] m_way   [NM];             // BtoT: way of the S copy
  logic [SINK_W-1:0] m_sink [NM];

  line_t        b_line [NWB];
  logic [511:0] b_data [NWB];
  logic          b_rd  [NWB];              // COH: ReleaseData (else Release, no data)
  shrink_e       b_par [NWB];
  logic [BW-1:0] b_head, b_tail;
  logic [BW:0]  b_cnt;                     // occupied (COH: until the ReleaseAck)
  logic [BW:0]  b_un;                      // not yet sent (== b_cnt without COH)

  logic          m_free_v;
  logic [MW-1:0] m_free_i;
  logic [MW:0]   m_nfree;
  always_comb begin
    m_free_v = 1'b0; m_free_i = '0; m_nfree = '0;
    for (int i = NM - 1; i >= 0; i--) if (m_st[i] == M_FREE) begin m_free_v = 1'b1; m_free_i = MW'(i); m_nfree = m_nfree + 1'b1; end
  end
  function automatic logic mshr_match(input line_t l, output logic [MW-1:0] idx);
    logic h;
    h = 1'b0; idx = '0;
    for (int i = 0; i < NM; i++) if (m_st[i] != M_FREE && m_line[i] == l) begin h = 1'b1; idx = MW'(i); end
    return h;
  endfunction

  // fill bus: the memory response, or (COH) a GrantData
  assign fill_v    = COH ? (coh_d.valid && coh_d.op == D_GRANTD) : mem_rsp.rvalid;
  assign fill_id   = COH ? coh_d.source[MW-1:0] : mem_rsp.rid[MW-1:0];
  assign fill_data = COH ? coh_d.data : mem_rsp.rdata;
  assign coh_d_rdy = 1'b1;

  // COH: a line with a Release not yet acknowledged (sent or waiting in the
  // WBB) gets no MSHR until the ReleaseAck
  function automatic logic wbb_has(input line_t l);
    logic h;
    h = 1'b0;
    if (COH)
      for (int k = 0; k < NWB; k++) begin
        logic [BW:0] age;
        age = (BW+1)'(BW'(k) - BW'(b_tail - b_cnt));   // 0 = oldest occupied entry
        if (age < b_cnt && b_line[k] == l) h = 1'b1;
      end
    return h;
  endfunction

  // data of a line held in an MSHR buffer or arriving on the fill bus now
  function automatic logic buf_look(input line_t l, input logic [2:0] dw, output logic [63:0] d,
                                    output logic present, output logic [MW-1:0] idx);
    logic h;
    h = mshr_match(l, idx);
    present = h;
    d = m_data[idx][dw*64 +: 64];
    if (h && m_st[idx] == M_FILLED) return 1'b1;
    if (h && m_st[idx] == M_WAIT && fill_v && fill_id == idx) begin d = fill_data[dw*64 +: 64]; return 1'b1; end
    return 1'b0;
  endfunction

  // ---------------------------------------------------------------- way cache
  logic          wc_v   [2];
  line_t         wc_l   [2];
  logic [WW-1:0] wc_w   [2];
  logic          wc_rr;

  // ---------------------------------------------------------------- flush FSM
  typedef enum logic [1:0] { F_IDLE, F_DRAIN, F_SCAN } fs_e;
  fs_e            f_st;
  logic [IW+WW:0] fl_idx;
  logic [IW-1:0]  fl_set;
  logic [WW-1:0]  fl_way;
  assign fl_set = fl_idx[WW +: IW];
  assign fl_way = fl_idx[WW-1:0];
  logic quiet;
  always_comb begin
    quiet = (b_un == 0);
    for (int i = 0; i < NM; i++) if (m_st[i] != M_FREE) quiet = 1'b0;
  end
  logic no_alloc;
  assign no_alloc = flush_req || (f_st != F_IDLE);

  // ---------------------------------------------------------------- COH probe unit
  typedef enum logic [2:0] { P_IDLE, P_TAG, P_TAGW, P_DAT, P_DATW } ps_e;
  ps_e            pb_st;
  line_t          pb_line;
  logic           pb_ton;
  logic [WW-1:0]  pb_way;
  coh_c_t         pc_q;                  // ProbeAck(Data) waiting for the C channel
  logic           pb_busy;
  assign pb_busy = COH && (pb_st != P_IDLE || pc_q.valid);
  // AMO / SC line lock: set by the ownership request (a mask-0 store with
  // st.lock, done once the line is T), held until the real write or lk_clr;
  // a probe to that line waits meanwhile (the AMO needs no message to finish)
  // An LR's lock (st.data[0] = 1) is timed: it holds the line for at most
  // LK_LR cycles so that the SC of a short LR/SC loop succeeds (forward
  // progress; two harts would otherwise keep taking the line from each other)
  localparam int LK_LR = 64;
  logic          lk_v;
  line_t         lk_line;
  logic [WW-1:0] lk_way;
  logic          lk_t;                 // timed (LR)
  logic [6:0]    lk_cnt;
  // Store hold: a line acquired for a store (NtoT / BtoT) is kept for up to
  // SH_CYC cycles or until a store writes it, so the store gets in before a
  // probe takes the line away again (two harts, one storing, one polling the
  // line, otherwise livelock: the store needs a few cycles after the Grant)
  localparam int SH_CYC = 16;
  logic          sh_v;
  line_t         sh_line;
  logic [WW-1:0] sh_way;
  logic [4:0]    sh_cnt;
  assign coh_b_rdy = COH && pb_st == P_IDLE && !pc_q.valid && !(lk_v && coh_b.line == lk_line) &&
                     !(sh_v && coh_b.line == sh_line);

  // ---------------------------------------------------------------- operation in the response stage
  typedef enum logic [3:0] { R_NONE, R_LDR, R_LDM, R_PTW, R_ST, R_PF, R_VICT, R_FL, R_PRB } rop_e;
  rop_e          r_op;
  logic [IW-1:0] r_set;
  logic [2:0]    r_dw;
  line_t         r_line;          // PTW / store / prefetch line
  logic [MW-1:0] r_m;             // install: the MSHR
  logic [WW-1:0] r_way;           // install victim / flush way
  logic          r_bump;          // flush read: fl_idx to advance
  rop_e          r2_op;           // tag2 operation in the response stage (R_ST / R_PF)
  logic [IW-1:0] r2_set;
  line_t         r2_line;

  function automatic logic tag2_hit(input line_t l, output logic [WW-1:0] way);
    logic h;
    h = 1'b0; way = '0;
    for (int w = 0; w < WAYS; w++)
      if (valid[r2_set][w] && t2_q[w*TAGW +: TAGW] == tag_of(l)) begin h = 1'b1; way = WW'(w); end
    return h;
  endfunction
  // tag compare of the response
  function automatic logic tag_hit(input line_t l, output logic [WW-1:0] way);
    logic h;
    h = 1'b0; way = '0;
    for (int w = 0; w < WAYS; w++)
      if (valid[r_set][w] && t_q[w*TAGW +: TAGW] == tag_of(l)) begin h = 1'b1; way = WW'(w); end
    return h;
  endfunction

  // COH: way w of set s holds an S copy with a BtoT upgrade in flight
  function automatic logic up_busy(input logic [IW-1:0] st, input logic [WW-1:0] w);
    logic b;
    b = 1'b0;
    for (int i = 0; i < NM; i++)
      if (m_st[i] != M_FREE && m_op[i] == A_BTOT && !m_lost[i] && set_of(m_line[i]) == st && m_way[i] == w) b = 1'b1;
    if (lk_v && set_of(lk_line) == st && lk_way == w) b = 1'b1;     // the locked AMO / SC line
    if (sh_v && set_of(sh_line) == st && sh_way == w) b = 1'b1;     // a line held for its store
    return b;
  endfunction

  // ---------------------------------------------------------------- install candidate
  logic          in_v;
  logic [MW-1:0] in_m;
  logic [IW-1:0] in_set;
  logic [WW-1:0] in_way;
  logic          in_dirty;
  always_comb begin
    logic f;
    in_v = 1'b0; in_m = '0;
    for (int i = NM - 1; i >= 0; i--) if (m_st[i] == M_FILLED && !(COH && m_nodat[i])) begin in_v = 1'b1; in_m = MW'(i); end
    in_set = set_of(m_line[in_m]);
    f = 1'b0; in_way = plru_victim(plru[in_set]);
    for (int w = 0; w < WAYS; w++) if (!f && !valid[in_set][w]) begin f = 1'b1; in_way = WW'(w); end
    // COH: never evict an S copy waiting for its BtoT upgrade (a Grant
    // without data would land in a reused way)
    if (COH && !f && up_busy(in_set, in_way)) begin
      logic g;
      g = 1'b0;
      for (int w = 0; w < WAYS; w++) if (!g && !up_busy(in_set, WW'(w))) begin g = 1'b1; in_way = WW'(w); end
      if (!g) in_v = 1'b0;                          // all ways wait for upgrades: later
    end
    // (COH: every valid victim is read first, also a clean one: its tag goes
    // into the Release)
    in_dirty = valid[in_set][in_way] && (dirty[in_set][in_way] || COH);
  end
  // COH: an upgrade granted without data (BtoT, copy still valid)
  logic          up_v;
  logic [MW-1:0] up_m;
  always_comb begin
    up_v = 1'b0; up_m = '0;
    if (COH) for (int i = NM - 1; i >= 0; i--) if (m_st[i] == M_FILLED && m_nodat[i]) begin up_v = 1'b1; up_m = MW'(i); end
  end
  // COH: the GrantAck register (sent when the granted line is installed)
  coh_e_t        e_q;
  logic          e_free;
  assign e_free = !COH || !e_q.valid || coh_e_rdy;
  assign coh_e = e_q;


  // ---------------------------------------------------------------- PTW request register
  logic        pt_busy;        // accepted; answered with ptw_rvalid
  logic [55:0] pt_addr;
  logic        pt_need;        // needs an array read
  assign ptw_gnt = ptw_req && !pt_busy;

  // ---------------------------------------------------------------- store way lookup
  logic          st_wc;          // store line in the way cache
  logic [WW-1:0] st_way;
  line_t         st_l;
  assign st_l = st.addr[55:6];
  always_comb begin
    st_wc = 1'b0; st_way = '0;
    for (int k = 0; k < 2; k++) if (wc_v[k] && wc_l[k] == st_l) begin st_wc = 1'b1; st_way = wc_w[k]; end
  end

  // flush scan: next dirty line
  logic fl_dirty;
  // (COH: no D$ writeback needed for fence.i: an I$ Get probes the owner)
  assign fl_dirty = !COH && valid[fl_set][fl_way] && dirty[fl_set][fl_way];

  // ---------------------------------------------------------------- arbiter
  typedef enum logic [3:0] { O_NONE, O_IN2, O_IN, O_INRD, O_FL, O_PTW, O_LDM, O_LDR, O_STW, O_STT, O_PF, O_PRB } op_e;
  op_e op;
  logic st_blocked;
  assign st_blocked = (f_st != F_IDLE) || flush_req || pb_busy;
  logic wbb_room;        // room for one more writeback, counting the one in flight
  assign wbb_room = (b_cnt + ((r_op == R_FL || r_op == R_VICT) ? 1 : 0)) < NWB;
  logic in_ok;           // COH: no probe in progress, GrantAck slot free
  assign in_ok = !pb_busy && e_free;
  logic          st_can_w, st_can_t;   // store write / tag check possible
  logic          st_lost;              // stores are urgent: they go before R-stage load reads
  logic [3:0]    st_wait;              // cycles the current store has waited
  logic          pf_can;               // prefetch presence check possible
  logic          st_mw, pf_mw;     // store / prefetch line already has an MSHR
  logic [MW-1:0] st_mwi, pf_mwi;
  // (COH: a lock is not granted while a probe for that line waits: an LR
  // spin loop would otherwise re-lock the line forever)
  logic st_lk_hold;
  assign st_lk_hold = COH && st.lock && coh_b.valid && coh_b.line == st_l && !(lk_v && lk_line == st_l);
  assign st_can_w = st.valid && !st_blocked && st_wc && !st_lk_hold;
  assign st_can_t = st.valid && !st_blocked && r2_op != R_ST && !st_mw && !st_wc;
  always_comb begin
    st_mw = mshr_match(st_l, st_mwi);
    pf_mw = mshr_match(pf_line, pf_mwi);
  end
  assign pf_can = pf_req && !no_alloc && r2_op != R_PF && !pf_mw;
  always_comb begin
    op = O_NONE;
    if (r_op == R_VICT)                                         op = O_IN2;
    else if (COH && pb_st == P_DAT)                             op = O_PRB;   // probe: dirty line read
    else if (in_v && !in_dirty && in_ok)                        op = O_IN;
    else if (in_v && in_dirty && wbb_room && in_ok)             op = O_INRD;
    else if (f_st == F_SCAN && !fl_idx[IW+WW] && fl_dirty && wbb_room) op = O_FL;
    else if (pt_busy && pt_need)                                op = O_PTW;
    else if (rq_m_v)                                            op = O_LDM;
    // an urgent store first; so are, with COH, an ownership request (lock,
    // mask 0: it must set its lock before the probe the L2 is about to send
    // arrives) and a store to the line just acquired for it (store hold:
    // another hart is likely waiting for the line, and spinning loads of
    // this hart would otherwise hold the store back for 8 cycles)
    else if ((st_lost || (COH && (st.lock || (sh_v && st_l == sh_line)))) && st_can_w) op = O_STW;
    else if (rq_r_v)                                            op = O_LDR;
    else if (st_can_w)                                          op = O_STW;
  end
  // tag2 operation (any cycle without an install, which writes both copies)
  typedef enum logic [1:0] { T2_NONE, T2_ST, T2_PF, T2_PRB } t2op_e;
  t2op_e op2;
  always_comb begin
    op2 = T2_NONE;
    if (!(op == O_IN || op == O_IN2)) begin
      if (COH && pb_st == P_TAG) op2 = T2_PRB;     // probe tag check first
      else if (st_can_t)         op2 = T2_ST;
      else if (pf_can)           op2 = T2_PF;
    end
    t2_en  = (op2 != T2_NONE);
    t2_set = (op2 == T2_PRB) ? set_of(pb_line) : (op2 == T2_ST) ? set_of(st_l) : set_of(pf_line);
  end
  assign rq_m_gnt = (op == O_LDM);
  assign rq_r_gnt = (op == O_LDR);


  // a store write that rides along with a load / walker read of another bank
  logic [2:0] rd_bank;
  always_comb
    unique case (op)
      O_PTW:   rd_bank = pt_addr[5:3];
      O_LDM:   rd_bank = rq_m_idx[5:3];
      O_LDR:   rd_bank = rq_r_idx[5:3];
      default: rd_bank = '0;
    endcase
  logic co_st;
  // An M-stage SC / AMO write does not ride along with an R-stage load: the
  // load's index comes from the bypass network, and the SC / AMO completion
  // (-> writeback bus -> bypass) must not depend on it (combinational loop).
  logic [2:0] rd_bank_m;
  assign rd_bank_m = (op == O_PTW) ? pt_addr[5:3] : rq_m_idx[5:3];
  assign co_st = st_can_w && st.addr[5:3] != rd_bank &&
                 (op == O_PTW || op == O_LDM || (op == O_LDR && !st.m_op));
  logic st_wr;                     // a store writes the array this cycle
  assign st_wr = (op == O_STW) || co_st;
  assign st_done = st_wr;
  assign st_done_m = (op == O_STW) ||
                     (st_can_w && (op == O_PTW || op == O_LDM) && st.addr[5:3] != rd_bank_m);

  // array port drive
  always_comb begin
    logic [2:0] sb;
    logic [MW-1:0] m;
    logic [WW-1:0] w;
    sb = st.addr[5:3];
    m = '0; w = '0;                   // (defaults: no synthesis loop through them)
    a_en = 1'b0; a_we = 1'b0; a_twe = 1'b0; a_dat = 1'b0; a_set = '0; a_wway = '0; a_wtag = '0;
    for (int b = 0; b < NBK; b++) begin bk_en[b] = 1'b0; bk_we[b] = 1'b0; bk_wd[b] = '0; bk_wm[b] = '0; bk_set[b] = '0; end
    unique case (op)
      O_IN2, O_IN: begin   // write the filled line (O_IN2: into the victim read out last cycle)
        m = (op == O_IN2) ? r_m : in_m;
        w = (op == O_IN2) ? r_way : in_way;
        a_en = 1'b1; a_we = 1'b1; a_twe = 1'b1;
        a_set = (op == O_IN2) ? r_set : in_set;
        a_wway = WAYS'(1) << w;
        a_wtag = {WAYS{tag_of(m_line[m])}};
        for (int b = 0; b < NBK; b++) begin
          bk_en[b] = 1'b1; bk_we[b] = 1'b1; bk_set[b] = a_set;
          bk_wd[b] = {WAYS{m_data[m][b*64 +: 64]}};
          bk_wm[b] = (WAYS*8)'(8'hFF) << (w * 8);
        end
      end
      O_INRD, O_FL, O_PRB: begin
        a_en = 1'b1; a_set = (op == O_FL) ? fl_set : (op == O_PRB) ? set_of(pb_line) : in_set;
        for (int b = 0; b < NBK; b++) begin bk_en[b] = 1'b1; bk_set[b] = a_set; end
      end
      O_PTW, O_LDM, O_LDR: begin
        a_en = 1'b1;
        a_set = (op == O_PTW) ? pt_addr[6 +: IW] : (op == O_LDM) ? rq_m_idx[6 +: IW] : rq_r_idx[6 +: IW];
        bk_en[rd_bank] = 1'b1; bk_set[rd_bank] = a_set;
      end
      default: ;
    endcase
    if (st_wr) begin                  // store: data bank only, way from the way cache
      bk_en[sb] = 1'b1; bk_we[sb] = 1'b1; bk_set[sb] = set_of(st_l);
      bk_wd[sb] = {WAYS{st.data}};
      bk_wm[sb] = (WAYS*8)'(st.mask) << (st_way * 8);
    end
  end

  // ---------------------------------------------------------------- responses
  // load response
  logic          lr_hit_arr;
  logic [WW-1:0] lr_way;
  logic          lr_buf, lr_mh;
  logic [MW-1:0] lr_mi;
  logic [63:0]   lr_bdata;
  logic          lr_alloc;
  always_comb begin
    line_t l;
    l = rsp_pa[55:6];
    rsp_v = (r_op == R_LDR || r_op == R_LDM);
    rsp_m = (r_op == R_LDM);
    lr_hit_arr = rsp_v && rsp_pa_ok && tag_hit(l, lr_way);
    lr_buf = buf_look(l, rsp_pa[5:3], lr_bdata, lr_mh, lr_mi) && rsp_v && rsp_pa_ok;
    rsp_hit  = lr_hit_arr || lr_buf;
    rsp_data = lr_hit_arr ? d_q[lr_way][rsp_pa[5:3]*64 +: 64] : lr_bdata;
    lr_alloc = rsp_v && rsp_pa_ok && !rsp_hit && !lr_mh && m_free_v && !no_alloc && !wbb_has(l);
    rsp_mshr_v = rsp_v && rsp_pa_ok && !rsp_hit && (lr_mh || lr_alloc);
    rsp_mshr   = lr_mh ? lr_mi : m_free_i;
    rsp_new    = lr_alloc;
    rsp_pf     = lr_mh && m_pf[lr_mi];
  end

  // wait port
  always_comb begin
    logic present;
    wt_hit  = wt_req && buf_look(wt_addr[55:6], wt_addr[5:3], wt_data, present, wt_mshr);
    wt_gone = wt_req && !present;
  end

  // PTW response
  logic          pr_hit;
  logic [WW-1:0] pr_way;
  logic          pr_buf, pr_mh;
  logic [MW-1:0] pr_mi;
  logic [63:0]   pr_bdata;
  logic          pr_alloc;
  always_comb begin
    pr_hit = (r_op == R_PTW) && tag_hit(pt_addr[55:6], pr_way);
    pr_buf = pt_busy && buf_look(pt_addr[55:6], pt_addr[5:3], pr_bdata, pr_mh, pr_mi);
    pr_alloc = (r_op == R_PTW) && !pr_hit && !pr_buf && !pr_mh && m_free_v && !no_alloc && !lr_alloc &&
               !wbb_has(pt_addr[55:6]);
  end

  // store tag check response
  // (COH: a hit without T is an S copy: the store needs a BtoT upgrade)
  logic          sr_hit, sr_hit_s;
  logic [WW-1:0] sr_way;
  logic          sr_mh, st_alloc, st_up;
  logic [MW-1:0] sr_mi;
  always_comb begin
    logic h;
    h = (r2_op == R_ST) && tag2_hit(r2_line, sr_way);
    sr_hit   = h && (!COH || perm_t[r2_set][sr_way]);
    sr_hit_s = h && COH && !perm_t[r2_set][sr_way];
    sr_mh  = mshr_match(r2_line, sr_mi);
    st_alloc = (r2_op == R_ST) && !sr_hit && !sr_hit_s && !sr_mh && m_free_v && !no_alloc && !lr_alloc && !pr_alloc &&
               !wbb_has(r2_line);
    st_up    = sr_hit_s && !sr_mh && m_free_v && !no_alloc && !lr_alloc && !pr_alloc;
  end

  // prefetch response (keep two MSHRs for demand misses)
  logic          fr_hit, fr_mh, pf_alloc;
  logic [WW-1:0] fr_way;
  logic [MW-1:0] fr_mi;
  always_comb begin
    fr_hit = (r2_op == R_PF) && tag2_hit(r2_line, fr_way);
    fr_mh  = mshr_match(r2_line, fr_mi);
    pf_alloc = (r2_op == R_PF) && pf_req && pf_line == r2_line && !fr_hit && !fr_mh && (m_nfree > 2) &&
               !lr_alloc && !pr_alloc && !st_alloc && !st_up && !no_alloc && !wbb_has(r2_line);
  end
  // (a prefetch of a line that already has an MSHR is dropped without an array read)
  assign pf_gnt = pf_req && (((r2_op == R_PF) && pf_line == r2_line && (fr_hit || fr_mh || pf_alloc)) ||
                             (r2_op != R_PF && pf_mw));

  // ---------------------------------------------------------------- memory port
  logic          rq_v;
  logic [MW-1:0] rq_i;
  always_comb begin
    rq_v = 1'b0; rq_i = '0;
    for (int i = NM - 1; i >= 0; i--) if (m_st[i] == M_REQ) begin rq_v = 1'b1; rq_i = MW'(i); end
  end
  logic mem_is_wb, mem_is_rd;
  always_comb begin
    mem_req = '0;
    mem_is_wb = 1'b0; mem_is_rd = 1'b0;
    if (COH) ;                                      // channels below instead
    else if (b_un != 0) begin
      mem_is_wb = 1'b1;
      mem_req.valid = 1'b1; mem_req.we = 1'b1;
      mem_req.addr  = {b_line[b_head], 6'd0};
      mem_req.wdata = b_data[b_head];
    end else if (rq_v) begin
      mem_is_rd = 1'b1;
      mem_req.valid = 1'b1; mem_req.we = 1'b0;
      mem_req.id    = MID_DC | MID_W'(rq_i);
      mem_req.addr  = {m_line[rq_i], 6'd0};
    end
  end

  // COH channels: A from an MSHR waiting to request; C: the WBB head
  // (Release) before a probe answer, so a Release always precedes a
  // ProbeAck for its line
  logic c_is_wb, c_is_pa;
  always_comb begin
    coh_a = '0; coh_c = '0; c_is_wb = 1'b0; c_is_pa = 1'b0;
    if (COH) begin
      if (rq_v) coh_a = '{valid: 1'b1, op: m_op[rq_i], line: m_line[rq_i], source: MID_DC | MID_W'(rq_i)};
      if (b_un != 0) begin
        c_is_wb = 1'b1;
        coh_c = '{valid: 1'b1, op: b_rd[b_head] ? C_RELD : C_REL, param: b_par[b_head], line: b_line[b_head],
                  source: MID_W'(6'h20) | MID_W'(b_head), data: b_data[b_head]};
      end else if (pc_q.valid) begin
        c_is_pa = 1'b1; coh_c = pc_q;
      end
    end
  end

  assign flush_done = (f_st == F_SCAN) && fl_idx[IW+WW] && r_op != R_FL && b_un == 0;

  // ---------------------------------------------------------------- sequential
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int s = 0; s < SETS; s++) begin
        plru[s] <= '0;
        for (int w = 0; w < WAYS; w++) begin valid[s][w] <= 1'b0; dirty[s][w] <= 1'b0; pfb[s][w] <= 1'b0; perm_t[s][w] <= 1'b0; end
      end
      for (int i = 0; i < NM; i++) begin
        m_st[i] <= M_FREE; m_line[i] <= '0; m_pf[i] <= 1'b0;
        m_op[i] <= A_NTOB; m_tot[i] <= 1'b0; m_nodat[i] <= 1'b0; m_lost[i] <= 1'b0; m_way[i] <= '0; m_sink[i] <= '0;
      end
      b_head <= '0; b_tail <= '0; b_cnt <= '0; b_un <= '0;
      pb_st <= P_IDLE; pb_line <= '0; pb_ton <= 1'b0; pb_way <= '0; pc_q <= '0; e_q <= '0;
      lk_v <= 1'b0; lk_line <= '0; lk_way <= '0; lk_t <= 1'b0; lk_cnt <= '0;
      sh_v <= 1'b0; sh_line <= '0; sh_way <= '0; sh_cnt <= '0;
      lost_v <= 1'b0; lost_line <= '0; lost2_v <= 1'b0; lost2_line <= '0;
      f_st <= F_IDLE; fl_idx <= '0;
      r_op <= R_NONE; r_set <= '0; r_dw <= '0; r_line <= '0; r_m <= '0; r_way <= '0; r_bump <= 1'b0;
      r2_op <= R_NONE; r2_set <= '0; r2_line <= '0;
      pt_busy <= 1'b0; pt_need <= 1'b0; pt_addr <= '0; ptw_rvalid <= 1'b0; ptw_rdata <= '0;
      for (int k = 0; k < 2; k++) begin wc_v[k] <= 1'b0; wc_l[k] <= '0; wc_w[k] <= '0; end
      wc_rr <= 1'b0; st_lost <= 1'b0; st_wait <= '0;
    end else begin
      logic [BW:0]   bc, bu;
      logic [BW-1:0] bt;
      // way cache: updated on local copies and written back as whole arrays
      // (indexed and looped non-blocking writes to it from several places
      // were mis-scheduled by Verilator 5.028: a learnt entry was lost)
      logic          wcv_n [2];
      line_t         wcl_n [2];
      logic [WW-1:0] wcw_n [2];
      logic          wcrr_n;
      logic          inst;          // an install writes set inst_set this cycle
      logic [IW-1:0] inst_set;
      wcv_n = wc_v; wcl_n = wc_l; wcw_n = wc_w; wcrr_n = wc_rr;
      bc = b_cnt; bu = b_un; bt = b_tail;
      inst = (op == O_IN) || (op == O_IN2);
      inst_set = (op == O_IN2) ? r_set : in_set;

      // ---- response-stage register for next cycle
      r_op <= R_NONE;
      r_bump <= 1'b0;
      // a store that has waited 8 cycles, or a store queue filling up with
      // committed stores (st_urgent), gets priority over R-stage load reads
      if (st_can_w && !st_wr) begin
        if (st_wait != 4'hF) st_wait <= st_wait + 1'b1;
      end else if (st_wr) st_wait <= '0;
      st_lost <= st_urgent || st_wait >= 4'd8;
      unique case (op)
        O_INRD: begin r_op <= R_VICT; r_set <= in_set; r_m <= in_m; r_way <= in_way; end
        O_FL:   begin r_op <= R_FL; r_set <= fl_set; r_way <= fl_way; end
        O_PRB:  begin r_op <= R_PRB; r_set <= set_of(pb_line); r_way <= pb_way; end
        O_PTW:  begin r_op <= R_PTW; r_set <= pt_addr[6 +: IW]; r_dw <= pt_addr[5:3]; end
        O_LDM:  begin r_op <= R_LDM; r_set <= rq_m_idx[6 +: IW]; r_dw <= rq_m_idx[5:3]; end
        O_LDR:  begin r_op <= R_LDR; r_set <= rq_r_idx[6 +: IW]; r_dw <= rq_r_idx[5:3]; end
        default: ;
      endcase
      unique case (op2)
        T2_ST:   begin r2_op <= R_ST; r2_set <= set_of(st_l); r2_line <= st_l; end
        T2_PF:   begin r2_op <= R_PF; r2_set <= set_of(pf_line); r2_line <= pf_line; end
        T2_PRB:  begin r2_op <= R_PRB; r2_set <= set_of(pb_line); r2_line <= pb_line; end
        default: r2_op <= R_NONE;
      endcase

      // ---- installs
      if (op == O_IN2 || op == O_IN) begin
        logic [MW-1:0] m;
        logic [WW-1:0] w;
        logic [IW-1:0] s;
        m = (op == O_IN2) ? r_m : in_m;
        w = (op == O_IN2) ? r_way : in_way;
        s = (op == O_IN2) ? r_set : in_set;
        valid[s][w] <= 1'b1;
        dirty[s][w] <= 1'b0;
        pfb[s][w]   <= m_pf[m];
        plru[s]     <= plru_touch(plru[s], w);
        m_st[m]     <= M_FREE;
        if (COH) begin
          perm_t[s][w] <= m_tot[m];
          e_q <= '{valid: 1'b1, sink: m_sink[m]};          // GrantAck
          if (m_op[m] != A_NTOB) begin sh_v <= 1'b1; sh_line <= m_line[m]; sh_way <= w; sh_cnt <= 5'(SH_CYC); end
        end
      end
      // COH: upgrade granted without data: the S copy becomes T in place
      if (COH && up_v && !(op == O_IN || op == O_IN2) && in_ok) begin
        perm_t[set_of(m_line[up_m])][m_way[up_m]] <= 1'b1;
        e_q <= '{valid: 1'b1, sink: m_sink[up_m]};
        m_st[up_m] <= M_FREE;
        sh_v <= 1'b1; sh_line <= m_line[up_m]; sh_way <= m_way[up_m]; sh_cnt <= 5'(SH_CYC);
      end
      if (COH && e_q.valid && coh_e_rdy && !(op == O_IN || op == O_IN2) && !(up_v && in_ok)) e_q.valid <= 1'b0;
      lost2_v <= COH && r_op == R_VICT;
      lost2_line <= {t_q[r_way*TAGW +: TAGW], r_set};
      if (r_op == R_VICT) begin      // victim data is on the SRAM outputs now
        b_line[bt] <= {t_q[r_way*TAGW +: TAGW], r_set};
        b_data[bt] <= d_q[r_way];
        // (COH: a clean victim sends a Release without data)
        b_rd[bt]   <= !COH || dirty[r_set][r_way];
        b_par[bt]  <= (!COH || perm_t[r_set][r_way]) ? SH_TTON : SH_BTON;
        bt = bt + 1'b1; bc = bc + 1'b1; bu = bu + 1'b1;
      end
      // ---- fence.i flush
      if (r_op == R_FL) begin
        b_line[bt] <= {t_q[r_way*TAGW +: TAGW], r_set};
        b_data[bt] <= d_q[r_way];
        b_rd[bt]   <= 1'b1; b_par[bt] <= SH_TTON;
        bt = bt + 1'b1; bc = bc + 1'b1; bu = bu + 1'b1;
        dirty[r_set][r_way] <= 1'b0;
      end
      unique case (f_st)
        F_IDLE:  if (flush_req) begin f_st <= F_DRAIN; fl_idx <= '0; end
        F_DRAIN: if (quiet) f_st <= F_SCAN;
        F_SCAN: begin
          if (flush_done) f_st <= F_IDLE;
          else if (!fl_idx[IW+WW] && (op == O_FL || !fl_dirty)) fl_idx <= fl_idx + 1'b1;
        end
        default: f_st <= F_IDLE;
      endcase

      // ---- store write
      if (st_wr && (!COH || st.mask != '0)) begin     // (an ownership request writes nothing)
        dirty[set_of(st_l)][st_way] <= 1'b1;
        pfb[set_of(st_l)][st_way]   <= 1'b0;
      end
      if (COH && sh_v && !(op == O_IN || op == O_IN2) && !(up_v && in_ok)) begin   // (a new hold above wins)
        if ((st_wr && st_l == sh_line && st.mask != '0) || sh_cnt == 0) sh_v <= 1'b0;
        else sh_cnt <= sh_cnt - 1'b1;
      end
      if (COH) begin
        if (lk_clr || (st_wr && st.m_op && st.mask != '0) || (lk_v && lk_t && lk_cnt == 0)) lk_v <= 1'b0;
        if (lk_v && lk_t && lk_cnt != 0) lk_cnt <= lk_cnt - 1'b1;
        if (st_wr && st.lock) begin
          if (lk_v && lk_line == st_l) begin
            // already locked by this hart's LR: an SC / AMO keeps it until its
            // write; a repeated LR does not restart the timer
            if (!st.data[0]) lk_t <= 1'b0;
          end else begin
            lk_v <= 1'b1; lk_line <= st_l; lk_way <= st_way; lk_t <= st.data[0]; lk_cnt <= 7'(LK_LR);
          end
        end
      end

      // ---- way cache: learn from hits, forget on installs into the set
      begin
        logic          lv;
        line_t         ll;
        logic [WW-1:0] lw;
        lv = 1'b0; ll = '0; lw = '0;
        // (COH: a store's tag check goes first; only stores need the way
        // cache, and a load polling another line would otherwise take this
        // port every cycle and the store would never get to write)
        if (COH && sr_hit) begin lv = 1'b1; ll = r2_line; lw = sr_way; end
        else if (lr_hit_arr && (!COH || perm_t[r_set][lr_way])) begin lv = 1'b1; ll = rsp_pa[55:6]; lw = lr_way; end
        else if (sr_hit) begin lv = 1'b1; ll = r2_line; lw = sr_way; end
        if (lv && !(inst && set_of(ll) == inst_set)) begin
          logic dup;
          dup = 1'b0;
          for (int k = 0; k < 2; k++) if (wcv_n[k] && wcl_n[k] == ll) dup = 1'b1;
          if (!dup) begin
            wcv_n[wc_rr] = 1'b1; wcl_n[wc_rr] = ll; wcw_n[wc_rr] = lw; wcrr_n = !wc_rr;
          end
        end
        if (inst)
          // (the entry's line BEFORE this cycle, as the original non-blocking
          // code did: a slot just overwritten by a learnt line is still
          // dropped if its old line was in the installed set)
          for (int k = 0; k < 2; k++) if (set_of(wc_l[k]) == inst_set) wcv_n[k] = 1'b0;
      end

      // ---- replacement / prefetch-usefulness on load hits
      if (lr_hit_arr) begin
        if (!(inst && inst_set == r_set)) plru[r_set] <= plru_touch(plru[r_set], lr_way);
        if (!(inst && inst_set == r_set)) pfb[r_set][lr_way] <= 1'b0;
      end

      // ---- PTW
      ptw_rvalid <= 1'b0;
      if (ptw_gnt) begin pt_busy <= 1'b1; pt_need <= 1'b1; pt_addr <= ptw_addr; end
      if (op == O_PTW) pt_need <= 1'b0;
      if (pt_busy && !ptw_gnt) begin
        if (pr_hit) begin
          ptw_rvalid <= 1'b1; ptw_rdata <= d_q[pr_way][r_dw*64 +: 64]; pt_busy <= 1'b0;
        end else if (pr_buf) begin
          ptw_rvalid <= 1'b1; ptw_rdata <= pr_bdata; pt_busy <= 1'b0;
        end else if (r_op == R_PTW && !pr_mh && !pr_alloc) begin
          pt_need <= 1'b1;                     // no MSHR free: read again later
        end else if (r_op != R_PTW && !pt_need && !pr_mh) begin
          pt_need <= 1'b1;                     // our MSHR was installed: read the array
        end
      end

      // ---- memory port
      if (!COH && mem_rsp.gnt) begin
        if (mem_is_wb) begin b_head <= b_head + 1'b1; bc = bc - 1'b1; bu = bu - 1'b1; end
        if (mem_is_rd) m_st[rq_i] <= M_WAIT;
      end
      if (fill_v) begin
        m_data[fill_id] <= fill_data;
        m_st[fill_id]   <= M_FILLED;
      end
      if (COH) begin
        if (coh_a.valid && coh_a_rdy) m_st[rq_i] <= M_WAIT;
        if (c_is_wb && coh_c_rdy) begin b_head <= b_head + 1'b1; bu = bu - 1'b1; end
        if (coh_d.valid) begin
          logic [MW-1:0] di;
          di = coh_d.source[MW-1:0];
          unique case (coh_d.op)
            D_GRANTD: begin m_tot[di] <= coh_d.to_t; m_sink[di] <= coh_d.sink; m_nodat[di] <= 1'b0; end
            D_GRANT:  begin m_st[di] <= M_FILLED; m_tot[di] <= 1'b1; m_sink[di] <= coh_d.sink; m_nodat[di] <= 1'b1; end
            D_RELACK: bc = bc - 1'b1;
            default: ;
          endcase
        end
      end

      // ---- MSHR allocation (at most one per cycle)
      if (lr_alloc || pr_alloc || st_alloc || pf_alloc || st_up) begin
        m_st[m_free_i]   <= M_REQ;
        m_line[m_free_i] <= lr_alloc ? rsp_pa[55:6] : (pr_alloc ? pt_addr[55:6] : r2_line);
        m_pf[m_free_i]   <= pf_alloc;
        m_op[m_free_i]   <= st_up ? A_BTOT : st_alloc ? A_NTOT : A_NTOB;
        m_way[m_free_i]  <= sr_way;
        m_lost[m_free_i] <= 1'b0;
      end
      // a demand access to a line being prefetched makes it a demand line
      if (rsp_v && rsp_pa_ok && lr_mh && m_pf[lr_mi]) m_pf[lr_mi] <= 1'b0;
      // ---- COH probe unit
      if (COH) begin
        logic          pdone;              // the answer is decided this cycle
        logic          phit, pdirty, pperm;
        logic [WW-1:0] pw;
        coh_c_t        pa;
        pdone = 1'b0; phit = 1'b0; pdirty = 1'b0; pperm = 1'b0; pw = pb_way;
        pa = '{valid: 1'b1, op: C_PACK, param: SH_NTON, line: pb_line, source: MID_DC, data: '0};
        if (pc_q.valid && c_is_pa && coh_c_rdy) pc_q.valid <= 1'b0;
        unique case (pb_st)
          P_IDLE: if (coh_b.valid && coh_b_rdy) begin
            logic [MW-1:0] mi;
            logic          mh;
            pb_line <= coh_b.line; pb_ton <= coh_b.to_n;
            mh = mshr_match(coh_b.line, mi);
            if ((mh && !(m_op[mi] == A_BTOT && !m_lost[mi])) || wbb_has(coh_b.line)) begin
              // not in the array (being fetched, or released): no copy
              pc_q <= '{valid: 1'b1, op: C_PACK, param: SH_NTON, line: coh_b.line, source: MID_DC, data: '0};
            end else pb_st <= P_TAG;
          end
          P_TAG:  if (op2 == T2_PRB) pb_st <= P_TAGW;
          P_TAGW: begin                      // tag2 output for pb_line
            phit = tag2_hit(pb_line, pw);
            if (phit && dirty[r2_set][pw]) begin pb_way <= pw; pb_st <= P_DAT; end
            else begin
              pdone = 1'b1;
              if (phit) begin
                pperm = perm_t[r2_set][pw];
                pa.param = pperm ? (pb_ton ? SH_TTON : SH_TTOB) : (pb_ton ? SH_BTON : SH_BTOB);
              end
            end
          end
          P_DAT:  if (op == O_PRB) pb_st <= P_DATW;
          P_DATW: begin                      // the dirty line is on the data outputs
            phit = 1'b1; pdirty = 1'b1; pdone = 1'b1;
            pa.op = C_PACKD; pa.data = d_q[pb_way];
            pa.param = pb_ton ? SH_TTON : SH_TTOB;
          end
          default: pb_st <= P_IDLE;
        endcase
        lost_v <= pdone && phit;
        lost_line <= pb_line;
        if (pdone) begin
          logic [MW-1:0] mi;
          pc_q <= pa;
          pb_st <= P_IDLE;
          if (phit) begin
            logic [IW-1:0] ps;
            ps = set_of(pb_line);
            perm_t[ps][pw] <= 1'b0;
            dirty[ps][pw]  <= 1'b0;
            if (pb_ton) begin valid[ps][pw] <= 1'b0; pfb[ps][pw] <= 1'b0; end
          end
          for (int k = 0; k < 2; k++) if (wcl_n[k] == pb_line) wcv_n[k] = 1'b0;
          if (pb_ton && mshr_match(pb_line, mi) && m_op[mi] == A_BTOT) m_lost[mi] <= 1'b1;
        end
      end
      b_tail <= bt; b_cnt <= bc; b_un <= bu;
      wc_v <= wcv_n; wc_l <= wcl_n; wc_w <= wcw_n; wc_rr <= wcrr_n;
    end
  end

`ifdef KZ_L2C_TRACE
`ifndef KZ_DC_TRL
`define KZ_DC_TRL 50'h2200006
`endif
  longint unsigned tr_cyc;
  always_ff @(posedge clk) tr_cyc <= rst_n ? tr_cyc + 1 : 0;
  always_ff @(posedge clk) if (rst_n && COH) begin
    if (st.valid && st_l == `KZ_DC_TRL)
      $display("%0d %m DC st: can_w=%0d can_t=%0d wc=%0d blk=%0d mw=%0d wr=%0d op=%0d op2=%0d r2=%0d sh=%0d lk=%0d pb=%0d up_v=%0d in_ok=%0d mask=%h lock=%0d",
               tr_cyc, st_can_w, st_can_t, st_wc, st_blocked, st_mw, st_wr, op, op2, r2_op, sh_v, lk_v, pb_st, up_v, in_ok, st.mask, st.lock);
    if (r2_op == R_ST && r2_line == `KZ_DC_TRL) $display("%0d %m DC tagchk: hit=%0d hit_s=%0d up=%0d", tr_cyc, sr_hit, sr_hit_s, st_up);
  end
`endif
`ifdef KZ_TRACE
  always_ff @(posedge clk) if (rst_n) begin
    if (pr_alloc) kz_stat(ST_DC_PTW_MISS, 1);
    if (st_alloc) kz_stat(ST_DC_ST_MISS, 1);
    if (pf_alloc) kz_stat(ST_PF_ISSUE, 1);
    if (mem_rsp.gnt && mem_is_wb) kz_stat(ST_DC_WB, 1);
    if (lr_hit_arr && pfb[r_set][lr_way]) kz_stat(ST_PF_USEFUL, 1);
    if (st_wr && pfb[set_of(st_l)][st_way]) kz_stat(ST_PF_USEFUL, 1);
  end
`endif
`ifdef KZ_ASSERT
  always_ff @(posedge clk) if (rst_n) begin
    for (int i = 0; i < NM; i++)
      for (int j = i + 1; j < NM; j++)
        assert (m_st[i] == M_FREE || m_st[j] == M_FREE || m_line[i] != m_line[j])
          else $error("dcache: MSHR %0d and %0d both hold line %h", i, j, m_line[i]);
    assert (!fill_v || m_st[fill_id] == M_WAIT)
      else $error("dcache: fill for MSHR %0d in state %0d", fill_id, m_st[fill_id]);
    assert (!(st.valid && st.m_op) || st_done == st_done_m)
      else $error("dcache: SC / AMO write done %0d, reported %0d", st_done, st_done_m);
  end
`endif
endmodule
