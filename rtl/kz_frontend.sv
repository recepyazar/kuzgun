// ============================================================================
// Frontend: fetch PC, ITLB, 16 KiB 4-way I-cache, block-based 2-way BTB, RVC
// pre-decode (with 32-bit instructions straddling fetch blocks) and the fetch
// queue.
//
// One aligned FETCH_BYTES block is fetched per cycle.  The BTB (indexed by
// block) steers fetch with zero bubbles.  The authoritative prediction happens
// in the decode stage (TAGE-SC-L + RAS) which may redirect fetch.
//
// Arrays are synchronous SRAMs (kz_sram.sv).  Their read address is the
// NEXT fetch pc (the redirect / next-block / BTB-target mux, fpc_d), so the
// tag, data and BTB words for the block at fpc are ready at the start of the
// cycle that fetches it and a taken branch costs no bubble.
//   * I$ tags: one 1RW SRAM (64 sets x 4 ways), a second copy for the
//     prefetch-queue presence check.
//   * I$ data: 64/FETCH_BYTES 1RW banks, one per fetch block of a line; a
//     fetch reads one bank (all 4 ways) and picks the hit way.
//   * BTB: one 1R1W SRAM holding tag / slot / target; valid bits, direction
//     counters, cond flags and LRU stay in flops.  The fetch-time hit and way
//     travel with the instruction, so training needs no second read port.
// Valid bits live in flops and are sampled together with the SRAM read.
//
// A returning line goes to a one-line fill buffer (tag + data are written
// later, in a cycle in which fetch does not need the array port, or when the
// next line arrives); fetch reads the fill buffer directly, and in the cycle
// the line arrives it takes it straight from the fill bus.
//
// The I$ is non-blocking: IC_MSHR line fills can be outstanding, so a fill
// started on a wrong path never delays the miss of the correct path, and a
// tagged next-line prefetcher (degree IC_PF_DEG, within the 4 KiB page) runs
// ahead of fetch.  mem_cfg.inb_off restores the blocking I$ (one fill at a
// time, no prefetch).
// ============================================================================
module kz_frontend
  import kz_pkg::*;
(
  input  logic          clk,
  input  logic          rst_n,
  input  mem_cfg_t      mem_cfg,
  input  redirect_t     redirect,        // backend or decode
  input  logic          ic_flush,        // fence.i
  input  logic          tlb_flush,
  input  csr_state_t    csr,
  // PTW
  output ptw_req_t      ptw_req,
  input  ptw_rsp_t      ptw_rsp,
  // I-cache refill
  output line_req_t     mem_req,
  input  line_rsp_t     mem_rsp,
  // BTB update
  input  btb_upd_t      btb_upd,
  // fetch queue output
  output logic          fq_valid [FQ_WIN],
  output fetch_entry_t  fq       [FQ_WIN],
  input  logic [DEC_CW-1:0] fq_deq,
  output logic          fq_in_v [FETCH_SLOTS],    // entries enqueued this cycle (decode looks ahead)
  output fetch_entry_t  fq_in   [FETCH_SLOTS],
  // statistics
  output logic          stat_ic_stall,   // fetch wants a line that is not in the I$
  output logic          stat_itlb_stall  // fetch waits for a page walk
);
  // --------------------------------------------------------------------------
  // Fetch queue storage
  // --------------------------------------------------------------------------
  localparam int FQW = $clog2(FQ_SIZE);
  fetch_entry_t   fqm [FQ_SIZE];
  logic [FQW-1:0] fq_head, fq_tail;
  logic [FQW:0]   fq_cnt;

  for (genvar i = 0; i < FQ_WIN; i++) begin : g_fqo
    assign fq_valid[i] = (fq_cnt > i);
    assign fq[i]       = fqm[FQW'(fq_head + i)];
  end

  // --------------------------------------------------------------------------
  // Fetch state
  // --------------------------------------------------------------------------
  logic [63:0] fpc;
  logic [63:0] fpc_d;           // fetch pc of the next cycle (SRAM read address)
  logic        halted;          // after pushing a fault; wait for redirect
  logic        carry_v;
  logic [15:0] carry_half;
  logic [63:0] carry_pc;
  logic        carry_btb;       // the straddling instruction is predicted taken
  logic [63:0] carry_tgt;
  logic        carry_hit;
  logic [BTB_WAY_W-1:0] carry_way;

  // PTW fault latch
  logic        pf_v;
  logic [26:0] pf_vpn;
  logic [5:0]  pf_cause;

  // --------------------------------------------------------------------------
  // ITLB
  // --------------------------------------------------------------------------
  logic        tlb_hit;
  logic [43:0] tlb_ppn;
  logic [7:0]  tlb_perm;
  logic        xlat;
  assign xlat = csr.sv39 && (csr.priv != PRIV_M);

  kz_tlb #(.ENTRIES(ITLB_N)) u_itlb (
    .clk, .rst_n, .flush(tlb_flush),
    .l_vpn(fpc[38:12]), .l_hit(tlb_hit), .l_ppn(tlb_ppn), .l_perm(tlb_perm),
    .f_valid(ptw_rsp.valid && !ptw_rsp.is_d && !ptw_rsp.pf && !ptw_rsp.af), .f(ptw_rsp)
  );

  // --------------------------------------------------------------------------
  // I-cache: SRAM arrays + flop state
  // --------------------------------------------------------------------------
  // IC_SETS (<= 64: the set index must lie inside the 4 KiB page, VIPT) and
  // IC_WAYS are knobs (kz_pkg); the tag is the line address above the index
  localparam int IW      = $clog2(IC_SETS);
  localparam int ICW     = (IC_WAYS > 1) ? $clog2(IC_WAYS) : 1;
  localparam int IC_TAGW = 50 - IW;                // pa[55:6+IW]
  localparam int NBK = 64 / FETCH_BYTES;           // data banks (fetch blocks per line)
  localparam int BKI = $clog2(NBK);
  localparam int BKW = FETCH_BYTES * 8;            // bits per way per bank

  logic         ic_valid [IC_SETS][IC_WAYS];
  logic [ICW-1:0] ic_rr  [IC_SETS];
  logic         ic_pfb   [IC_SETS][IC_WAYS];       // prefetched line, not yet fetched from

  // fill buffer: the last line that arrived, not yet written to the arrays
  logic               fb_v;
  logic [49:0]        fb_line;
  logic [ICW-1:0]     fb_way;
  logic [511:0]       fb_data;
  logic               fb_pf;

  logic               ic_twe;                      // write the fill buffer to the arrays this cycle
  logic [IW-1:0]      ic_aidx;
  logic [IC_WAYS-1:0] fb_wm;
  logic [IC_WAYS*IC_TAGW-1:0] tag_q, tag2_q;
  logic [IC_WAYS*BKW-1:0]     bk_q [NBK];
  logic [IW-1:0]      p_ridx;                      // tag-copy read set (prefetch check)
  assign fb_wm   = IC_WAYS'(1) << fb_way;
  assign ic_aidx = ic_twe ? fb_line[IW-1:0] : fpc_d[6 +: IW];

  kz_sram_sp #(.DEPTH(IC_SETS), .WIDTH(IC_WAYS*IC_TAGW), .NSLICE(IC_WAYS)) u_itag (
    .clk, .en(1'b1), .we(ic_twe), .addr(ic_aidx),
    .wdata({IC_WAYS{fb_line[49:IW]}}), .wmask(fb_wm), .rdata(tag_q)
  );
  kz_sram_sp #(.DEPTH(IC_SETS), .WIDTH(IC_WAYS*IC_TAGW), .NSLICE(IC_WAYS)) u_itag2 (
    .clk, .en(1'b1), .we(ic_twe), .addr(ic_twe ? fb_line[IW-1:0] : p_ridx),
    .wdata({IC_WAYS{fb_line[49:IW]}}), .wmask(fb_wm), .rdata(tag2_q)
  );
  for (genvar b = 0; b < NBK; b++) begin : g_ibank
    kz_sram_sp #(.DEPTH(IC_SETS), .WIDTH(IC_WAYS*BKW), .NSLICE(IC_WAYS)) u_idata (
      .clk, .en(ic_twe || fpc_d[5:FOFF_W] == BKI'(b)), .we(ic_twe), .addr(ic_aidx),
      .wdata({IC_WAYS{fb_data[b*BKW +: BKW]}}), .wmask(fb_wm), .rdata(bk_q[b])
    );
  end

  // state sampled with the array read (describes the block at fpc)
  logic               rd_ok;                       // the read for fpc happened (port not taken by a write)
  logic [IC_WAYS-1:0] v_q;
  logic               p_rv_q;                      // prefetch-check read happened
  logic [49:0]        p_line_q;
  logic [IC_WAYS-1:0] v2_q;

  // I$ fills in flight (non-blocking)
  localparam int IMW = (IC_MSHR > 1) ? $clog2(IC_MSHR) : 1;
  typedef enum logic [1:0] { I_FREE, I_REQ, I_WAIT } ist_e;
  ist_e         im_st   [IC_MSHR];
  logic [49:0]  im_line [IC_MSHR];
  logic         im_pf   [IC_MSHR];     // allocated by the prefetcher
  logic         im_drop [IC_MSHR];     // fence.i while in flight: do not install
  // next-line prefetch queue
  localparam int IPQ = 8;
  logic [49:0]  ipq_line [IPQ];
  logic [2:0]   ipq_head, ipq_tail;
  logic [3:0]   ipq_cnt;

  // --------------------------------------------------------------------------
  // BTB: 2-way set-associative, indexed by fetch block.  Each way holds one
  // branch (slot = halfword offset) so two branches of one block coexist.
  // --------------------------------------------------------------------------
  // BTB_ENTRIES = 0: no BTB (a two-set dummy that is never written and
  // never hits, so synthesis removes it); fetch then runs sequentially
  localparam bit BTB_ON = BTB_ENTRIES > 0;
  localparam int BSETS = BTB_ON ? BTB_ENTRIES / BTB_WAYS : 2;
  localparam int BW = $clog2(BSETS);
  typedef struct packed {
    logic [19:0]        tag;
    logic [FSLOT_W-1:0] slot;
    logic [63:0]        tgt;
  } btb_e_t;
  localparam int BEW = $bits(btb_e_t);
  logic               btb_v    [BSETS][BTB_WAYS];
  logic               btb_cond [BSETS][BTB_WAYS];
  logic [1:0]         btb_ctr  [BSETS][BTB_WAYS];
  logic               btb_lru  [BSETS];          // way to replace next

  function automatic logic [BW-1:0] btb_idx(input logic [63:0] a); return a[FOFF_W +: BW]; endfunction
  function automatic logic [19:0]   btb_tg (input logic [63:0] a);
    return a[31:12] ^ {8'd0, a[FOFF_W+BW +: 12]};
  endfunction
  function automatic logic [FSLOT_W-1:0] slot_of(input logic [63:0] a); return a[FOFF_W-1:1]; endfunction

  logic [BTB_WAYS*BEW-1:0] btb_q;
  logic                    bw_we;
  logic [BW-1:0]           bw_idx;
  logic [BTB_WAY_W-1:0]    bw_way;
  btb_e_t                  bw_e;
  kz_sram_dp #(.DEPTH(BSETS), .WIDTH(BTB_WAYS*BEW), .NSLICE(BTB_WAYS)) u_btb (
    .clk, .re(1'b1), .raddr(btb_idx(fpc_d)), .rdata(btb_q),
    .we(bw_we), .waddr(bw_idx), .wdata({BTB_WAYS{bw_e}}), .wmask(BTB_WAYS'(1) << bw_way)
  );
  // a write to the set being read returned the old entry: bypass it
  logic                 byp_v;
  logic [BTB_WAY_W-1:0] byp_way;
  btb_e_t               byp_e;
  btb_e_t               be [BTB_WAYS];
  always_comb
    for (int w = 0; w < BTB_WAYS; w++)
      be[w] = (byp_v && byp_way == BTB_WAY_W'(w)) ? byp_e : btb_q[w*BEW +: BEW];

  logic [BW-1:0]        bi;
  logic                 b_taken;
  logic [FSLOT_W-1:0]   b_slot;
  logic [63:0]          b_tgt;
  logic                 s_hit [FETCH_SLOTS];       // an entry for the instruction at slot k
  logic [BTB_WAY_W-1:0] s_way [FETCH_SLOTS];
  logic [63:0]          s_tgt [FETCH_SLOTS];
  assign bi = btb_idx(fpc);
  always_comb begin
    b_taken = 1'b0; b_slot = '1; b_tgt = '0;
    for (int k = 0; k < FETCH_SLOTS; k++) begin s_hit[k] = 1'b0; s_way[k] = '0; s_tgt[k] = '0; end
    for (int w = 0; w < BTB_WAYS; w++) begin
      logic eh, tk;
      eh = BTB_ON && btb_v[bi][w] && (be[w].tag == btb_tg(fpc)) && (be[w].slot >= slot_of(fpc));
      tk = eh && (!btb_cond[bi][w] || btb_ctr[bi][w][1]);
      if (tk && (!b_taken || be[w].slot < b_slot)) begin
        b_taken = 1'b1; b_slot = be[w].slot; b_tgt = be[w].tgt;
      end
      for (int k = 0; k < FETCH_SLOTS; k++)
        if (eh && be[w].slot == FSLOT_W'(k) && !s_hit[k]) begin
          s_hit[k] = 1'b1; s_way[k] = BTB_WAY_W'(w); s_tgt[k] = be[w].tgt;
        end
    end
  end

  // --------------------------------------------------------------------------
  // Fetch datapath (combinational)
  // --------------------------------------------------------------------------
  logic        va_bad;
  logic [55:0] pa;
  logic        f_pf, f_af, ptw_af_hit;
  logic        need_ptw;
  logic        ic_hit, ic_arr_hit, ic_fill_hit, fb_hit, ic_known;
  logic [ICW-1:0] ic_way;
  logic [IMW-1:0] fid;
  assign fid = mem_rsp.rid[IMW-1:0];
  logic [FETCH_BYTES*8-1:0] fblk;

  assign va_bad = xlat && (fpc[63:39] != {25{fpc[38]}});

  always_comb begin
    f_pf = 1'b0;
    need_ptw = 1'b0;
    pa = fpc[55:0];
    if (xlat) begin
      pa = {tlb_ppn, fpc[11:0]};
      if (va_bad) f_pf = 1'b1;
      else if (!tlb_hit) begin
        if (pf_v && pf_vpn == fpc[38:12]) f_pf = (pf_cause == EXC_IPAGE);
        else need_ptw = 1'b1;
      end else begin
        // V, X, A; U-bit vs privilege
        if (!tlb_perm[0] || !tlb_perm[3] || !tlb_perm[6]) f_pf = 1'b1;
        if (csr.priv == PRIV_U && !tlb_perm[4]) f_pf = 1'b1;
        if (csr.priv == PRIV_S &&  tlb_perm[4]) f_pf = 1'b1;
      end
    end
  end
  assign ptw_af_hit = xlat && !tlb_hit && pf_v && pf_vpn == fpc[38:12] && pf_cause == EXC_IACCESS;
  // (PMP: checked at the fetch pc, 2 bytes; a fetch block running into a
  // region with other permissions is not split)
  assign f_af = !f_pf && !need_ptw && (ptw_af_hit || !(is_dram({8'd0, pa}) || is_brom({8'd0, pa})) ||
                                       !pmp_ok(csr, pa, 2, csr.priv, 3'b100));

  always_comb begin
    logic [BKI-1:0] cb;
    logic [IC_WAYS*BKW-1:0] wq;
    ic_arr_hit = 1'b0;
    ic_way = '0;
    for (int w = 0; w < IC_WAYS; w++)
      if (v_q[w] && tag_q[w*IC_TAGW +: IC_TAGW] == pa[55:6+IW]) begin ic_arr_hit = rd_ok; ic_way = ICW'(w); end
    fb_hit = fb_v && fb_line == pa[55:6];
    // the missing line arrives on the fill port this cycle: fetch from it directly
    ic_fill_hit = mem_rsp.rvalid && im_st[fid] == I_WAIT && !im_drop[fid] && im_line[fid] == pa[55:6] && !ic_flush;
    ic_hit   = ic_arr_hit || fb_hit || ic_fill_hit;
    ic_known = rd_ok || fb_hit || ic_fill_hit;     // hit or miss can be decided
    cb = pa[5:FOFF_W];
    wq = bk_q[cb];
    fblk = ic_fill_hit ? mem_rsp.rdata[cb*BKW +: BKW] :
           fb_hit      ? fb_data[cb*BKW +: BKW] : wq[ic_way*BKW +: BKW];
  end

  // pre-decode
  fetch_entry_t pe [FETCH_SLOTS];
  logic [FSLOT_W:0] pn;
  logic [63:0] next_fpc;
  logic        n_carry_v;
  logic [15:0] n_carry_half;
  logic [63:0] n_carry_pc;
  logic        n_carry_btb;
  logic [63:0] n_carry_tgt;
  logic        n_carry_hit;
  logic [BTB_WAY_W-1:0] n_carry_way;

  always_comb begin
    logic [63:0] blk;
    logic [15:0] h [FETCH_SLOTS];
    int pos;
    fetch_entry_t lp [FETCH_SLOTS];
    logic stop;
    // (loop temporaries declared and defaulted here: declared in the loop
    // body and assigned on some paths only, synthesis kept their old value
    // through a combinational loop)
    fetch_entry_t e;
    logic [31:0] r32;
    e = '0; r32 = '0;
    blk = fpc & ~64'(FETCH_BYTES - 1);
    for (int k = 0; k < FETCH_SLOTS; k++) h[k] = fblk[16*k +: 16];
    for (int k = 0; k < FETCH_SLOTS; k++) lp[k] = '0;
    pn = '0;
    stop = 1'b0;
    next_fpc = blk + 64'(FETCH_BYTES);
    n_carry_v = 1'b0; n_carry_half = '0; n_carry_pc = '0; n_carry_btb = 1'b0; n_carry_tgt = '0;
    n_carry_hit = 1'b0; n_carry_way = '0;
    pos = int'(slot_of(fpc));
    if (carry_v) begin
      lp[0].pc  = carry_pc;
      lp[0].raw = {h[0], carry_half};
      lp[0].btb_taken  = carry_btb;
      lp[0].btb_target = carry_tgt;
      lp[0].btb_hit    = carry_hit;
      lp[0].btb_way    = carry_way;
      pn  = 1;
      pos = 1;
      if (carry_btb) begin
        stop = 1'b1;
        next_fpc = carry_tgt;
      end
    end
    for (int k = 0; k < FETCH_SLOTS; k++) begin
      logic tk;
      logic [63:0] tg;
      tk = b_taken && (b_slot == FSLOT_W'(k));
      tg = tk ? b_tgt : s_tgt[k];
      if (!stop && pos == k) begin
        if (h[k][1:0] != 2'b11 || k < FETCH_SLOTS - 1) begin
          // (r32: a temporary: Verilator 5.028 sign-extends a ternary of 16-bit
          // concatenations when it is shifted into a wide struct)
          r32 = {h[(k+1) % FETCH_SLOTS], h[k]};
          if (h[k][1:0] != 2'b11) r32[31:16] = '0;
          e = '0;
          e.pc  = blk + 64'(2*k);
          e.raw = r32;
          e.btb_taken  = tk;
          e.btb_target = tg;
          e.btb_hit    = s_hit[k];
          e.btb_way    = s_way[k];
          lp[FSLOT_W'(pn)] = e;
          pn  = pn + 1;
          pos = (h[k][1:0] != 2'b11) ? k + 1 : k + 2;
          if (tk) begin stop = 1'b1; next_fpc = b_tgt; end
        end else begin
          n_carry_v    = 1'b1;
          n_carry_half = h[k];
          n_carry_pc   = blk + 64'(2*k);
          n_carry_btb  = tk;
          n_carry_tgt  = tg;
          n_carry_hit  = s_hit[k];
          n_carry_way  = s_way[k];
          stop = 1'b1;
        end
      end
    end
    for (int k = 0; k < FETCH_SLOTS; k++) pe[k] = lp[k];
  end

  // fault entry
  fetch_entry_t fault_e;
  always_comb begin
    fault_e = '0;
    fault_e.pc    = carry_v ? carry_pc : fpc;
    fault_e.exc   = 1'b1;
    fault_e.cause = f_pf ? EXC_IPAGE : EXC_IACCESS;
    fault_e.tval  = fpc;
    fault_e.raw   = 32'h0000_0003;   // treated as a 32-bit instruction
  end

  logic fq_room;
  assign fq_room = (fq_cnt + FETCH_SLOTS <= FQ_SIZE);

  logic do_fault, do_fetch;
  assign do_fault = !halted && fq_room && (f_pf || f_af);
  assign do_fetch = !halted && fq_room && !f_pf && !f_af && !need_ptw && ic_hit;

  for (genvar k = 0; k < FETCH_SLOTS; k++) begin : g_fqin
    assign fq_in_v[k] = !redirect.valid && ((do_fetch && k < pn) || (do_fault && k == 0));
    assign fq_in[k]   = do_fault ? fault_e : pe[k];
  end

  assign ptw_req.valid = !halted && need_ptw;
  assign ptw_req.vpn   = fpc[38:12];

  always_comb begin
    if (redirect.valid)  fpc_d = redirect.pc;
    else if (do_fetch)   fpc_d = next_fpc;
    else                 fpc_d = fpc;
  end

  // --------------------------------------------------------------------------
  // I$ misses, fills and next-line prefetch
  // --------------------------------------------------------------------------
  logic f_want;                 // fetch needs the line at pa
  assign f_want = !halted && !f_pf && !f_af && !need_ptw;
  assign stat_ic_stall   = f_want && !ic_hit;
  assign stat_itlb_stall = !halted && need_ptw;
  logic ipf_en;
  assign ipf_en = HAS_IPF && !mem_cfg.ipf_off && !mem_cfg.inb_off;   // (HAS_IPF = 0: no prefetch logic)

  // fill arrival / fill-buffer drain
  logic fill_ok;
  assign fill_ok = mem_rsp.rvalid && !im_drop[fid] && !ic_flush;
  // drain when fetch will not use the array read (stalled), or to make room
  assign ic_twe  = fb_v && !ic_flush && (fill_ok || (!do_fetch && !redirect.valid));

  logic           im_free_v, im_busy, d_mh;
  logic [IMW-1:0] im_free_i, d_mi;
  logic [IMW:0]   im_nfree;
  logic [49:0]    pq_l;
  logic           pq_arr, pq_mh, pq_fb, p_ok;
  always_comb begin
    im_free_v = 1'b0; im_free_i = '0; im_nfree = '0; im_busy = 1'b0;
    d_mh = 1'b0; d_mi = '0; pq_mh = 1'b0;
    pq_l = ipq_line[ipq_head];
    for (int i = IC_MSHR - 1; i >= 0; i--) begin
      if (im_st[i] == I_FREE) begin im_free_v = 1'b1; im_free_i = IMW'(i); im_nfree = im_nfree + 1'b1; end
      else im_busy = 1'b1;
      if (im_st[i] != I_FREE && !im_drop[i] && im_line[i] == pa[55:6]) begin d_mh = 1'b1; d_mi = IMW'(i); end
      if (im_st[i] != I_FREE && !im_drop[i] && im_line[i] == pq_l) pq_mh = 1'b1;
    end
    // presence check of the queue head: tag copy read in the previous cycle
    p_ok   = ipq_cnt != 0 && p_rv_q && p_line_q == pq_l;
    pq_fb  = fb_v && fb_line == pq_l;
    pq_arr = 1'b0;
    for (int w = 0; w < IC_WAYS; w++)
      if (v2_q[w] && tag2_q[w*IC_TAGW +: IC_TAGW] == pq_l[49:IW]) pq_arr = 1'b1;
  end

  // demand miss: new fill, or a late prefetch that becomes a demand fill
  logic d_alloc, d_late;
  assign d_alloc = f_want && ic_known && !ic_hit && !d_mh && im_free_v && !redirect.valid && !ic_flush &&
                   (!mem_cfg.inb_off || !im_busy);
  assign d_late  = f_want && ic_known && !ic_hit && d_mh && im_pf[d_mi];
  // prefetch queue head: drop if present / in flight, else take an MSHR (one stays free)
  logic pq_alloc, pq_pop;
  assign pq_alloc = ipf_en && p_ok && !pq_arr && !pq_fb && !pq_mh && !d_alloc && im_nfree > 1 && !ic_flush;
  assign pq_pop   = p_ok && (pq_arr || pq_fb || pq_mh || pq_alloc);

  // prefetch candidates: on a demand miss the next IC_PF_DEG lines, on the
  // first fetch from a prefetched line the line IC_PF_DEG ahead
  logic        pfb_arr, tag_hit_pf;
  assign pfb_arr    = ic_arr_hit && !fb_hit && !ic_fill_hit && ic_pfb[pa[6 +: IW]][ic_way];
  assign tag_hit_pf = do_fetch && (pfb_arr || (fb_hit && !ic_fill_hit && fb_pf));
  logic        pc_v [IC_PF_DEG];
  logic [49:0] pc_l [IC_PF_DEG];
  always_comb begin
    for (int k = 0; k < IC_PF_DEG; k++) begin
      pc_v[k] = 1'b0; pc_l[k] = '0;
      if (ipf_en && (d_alloc || d_late)) begin
        pc_l[k] = pa[55:6] + 50'(k + 1); pc_v[k] = 1'b1;
      end else if (ipf_en && tag_hit_pf && k == 0) begin
        pc_l[k] = pa[55:6] + 50'(IC_PF_DEG); pc_v[k] = 1'b1;
      end
      if (pc_l[k][49:6] != pa[55:12]) pc_v[k] = 1'b0;      // stay inside the page
    end
  end

  // tag-copy read address: the queue head of the next cycle
  logic [49:0] p_rline;
  always_comb begin
    logic [2:0] nh;
    logic [3:0] nc;
    nh = pq_pop ? ipq_head + 3'd1 : ipq_head;
    nc = pq_pop ? ipq_cnt - 4'd1 : ipq_cnt;
    p_rline = (nc == 0) ? pc_l[0] : ipq_line[nh];
  end
  assign p_ridx = p_rline[IW-1:0];

  logic [IMW-1:0] rq_i;
  logic           rq_v;
  always_comb begin
    rq_v = 1'b0; rq_i = '0;
    for (int i = IC_MSHR - 1; i >= 0; i--) if (im_st[i] == I_REQ) begin rq_v = 1'b1; rq_i = IMW'(i); end
    mem_req = '0;
    mem_req.valid = rq_v;
    mem_req.id    = MID_IC | MID_W'(rq_i);
    mem_req.addr  = {im_line[rq_i], 6'd0};
  end

  // --------------------------------------------------------------------------
  // BTB update (write port driven combinationally, flop state below).  The
  // fetch-time hit/way comes with the update; the SRAM is written only for a
  // new entry or a changed target.
  // --------------------------------------------------------------------------
  logic [BW-1:0]        ui;
  logic [BTB_WAY_W-1:0] uw;
  always_comb begin
    ui = btb_idx(btb_upd.pc);
    uw = btb_upd.way;
    if (!btb_upd.hit) begin
      uw = BTB_WAY_W'(btb_lru[ui]);
      for (int w = BTB_WAYS - 1; w >= 0; w--) if (!btb_v[ui][w]) uw = BTB_WAY_W'(w);
    end
    bw_we  = BTB_ON && btb_upd.valid && btb_upd.taken && (!btb_upd.hit || !btb_upd.same_tgt || !btb_v[ui][uw]);
    bw_idx = ui;
    bw_way = uw;
    bw_e   = '{tag: btb_tg(btb_upd.pc), slot: slot_of(btb_upd.pc), tgt: btb_upd.target};
  end

  // --------------------------------------------------------------------------
  // Sequential
  // --------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      fpc <= RESET_PC; halted <= 1'b0;
      carry_v <= 1'b0; carry_half <= '0; carry_pc <= '0; carry_btb <= 1'b0; carry_tgt <= '0;
      carry_hit <= 1'b0; carry_way <= '0;
      fq_head <= '0; fq_tail <= '0; fq_cnt <= '0;
      for (int i = 0; i < FQ_SIZE; i++) fqm[i] <= '0;
      pf_v <= 1'b0; pf_vpn <= '0; pf_cause <= '0;
      for (int i = 0; i < IC_MSHR; i++) begin im_st[i] <= I_FREE; im_line[i] <= '0; im_pf[i] <= 1'b0; im_drop[i] <= 1'b0; end
      for (int i = 0; i < IPQ; i++) ipq_line[i] <= '0;
      ipq_head <= '0; ipq_tail <= '0; ipq_cnt <= '0;
      rd_ok <= 1'b0; v_q <= '0; p_rv_q <= 1'b0; p_line_q <= '0; v2_q <= '0;
      fb_v <= 1'b0; fb_line <= '0; fb_way <= '0; fb_data <= '0; fb_pf <= 1'b0;
      byp_v <= 1'b0; byp_way <= '0; byp_e <= '0;
      for (int s = 0; s < IC_SETS; s++) begin
        ic_rr[s] <= '0;
        for (int w = 0; w < IC_WAYS; w++) begin ic_valid[s][w] <= 1'b0; ic_pfb[s][w] <= 1'b0; end
      end
      for (int i = 0; i < BSETS; i++) begin
        btb_lru[i] <= 1'b0;
        for (int w = 0; w < BTB_WAYS; w++) begin btb_v[i][w] <= 1'b0; btb_cond[i][w] <= 1'b0; btb_ctr[i][w] <= '0; end
      end
    end else begin
      // ---------------- PTW response latch ----------------
      if (ptw_rsp.valid && !ptw_rsp.is_d && (ptw_rsp.pf || ptw_rsp.af)) begin
        pf_v <= 1'b1; pf_vpn <= ptw_rsp.vpn; pf_cause <= ptw_rsp.pf ? EXC_IPAGE : EXC_IACCESS;
      end
      if (tlb_flush) pf_v <= 1'b0;

      // ---------------- fetch queue ----------------
      begin
        logic [FQW:0] cnt;
        logic [FQW-1:0] tl;
        cnt = fq_cnt - (FQW+1)'(fq_deq);
        tl  = fq_tail;
        fq_head <= fq_head + FQW'(fq_deq);
        if (redirect.valid) begin
          fq_head <= '0; fq_tail <= '0; cnt = '0;
        end else if (do_fault) begin
          fqm[tl] <= fault_e;
          tl = tl + 1'b1; cnt = cnt + 1'b1;
          fq_tail <= tl;
        end else if (do_fetch) begin
          for (int k = 0; k < FETCH_SLOTS; k++) if (k < pn) fqm[FQW'(tl + k)] <= pe[k];
          fq_tail <= tl + FQW'(pn);
          cnt = cnt + (FQW+1)'(pn);
        end
        fq_cnt <= cnt;
      end

      // ---------------- fetch pc ----------------
      fpc <= fpc_d;
      if (redirect.valid) begin
        halted <= 1'b0; carry_v <= 1'b0; pf_v <= 1'b0;
      end else if (do_fault) begin
        halted <= 1'b1; carry_v <= 1'b0;
      end else if (do_fetch) begin
        carry_v      <= n_carry_v;
        carry_half   <= n_carry_half;
        carry_pc     <= n_carry_pc;
        carry_btb    <= n_carry_btb;
        carry_tgt    <= n_carry_tgt;
        carry_hit    <= n_carry_hit;
        carry_way    <= n_carry_way;
      end

      // ---------------- array read bookkeeping ----------------
      rd_ok  <= !ic_twe;
      p_rv_q <= !ic_twe;
      p_line_q <= p_rline;
      for (int w = 0; w < IC_WAYS; w++) begin
        v_q[w]  <= ic_valid[fpc_d[6 +: IW]][w] && !ic_flush;
        v2_q[w] <= ic_valid[p_ridx][w] && !ic_flush;
      end
      byp_v   <= bw_we && bw_idx == btb_idx(fpc_d);
      byp_way <= bw_way;
      byp_e   <= bw_e;

      // ---------------- I-cache fills ----------------
      if (pfb_arr && do_fetch) ic_pfb[pa[6 +: IW]][ic_way] <= 1'b0;
      if (fb_hit && do_fetch && !ic_fill_hit) fb_pf <= 1'b0;
      if (ic_twe) begin                          // fill buffer -> arrays
        ic_valid[fb_line[IW-1:0]][fb_way] <= 1'b1;
        ic_pfb[fb_line[IW-1:0]][fb_way]   <= fb_pf && !(fb_hit && do_fetch && !ic_fill_hit);
        fb_v <= 1'b0;
      end
      if (rq_v && mem_rsp.gnt) im_st[rq_i] <= I_WAIT;
      if (mem_rsp.rvalid) begin
        if (fill_ok) begin
          logic [IW-1:0] s;
          logic [ICW-1:0] vw;
          logic found;
          logic [IC_WAYS-1:0] excl;              // way the fill buffer is draining into now
          s = im_line[fid][IW-1:0];
          for (int w = 0; w < IC_WAYS; w++) excl[w] = fb_v && fb_line[IW-1:0] == s && fb_way == ICW'(w);
          found = 1'b0; vw = ic_rr[s];
          for (int w = 0; w < IC_WAYS; w++)
            if (!found && !ic_valid[s][w] && !excl[w]) begin found = 1'b1; vw = ICW'(w); end
          if (!found) begin
            if (excl[vw]) vw = vw + 1'b1;
            ic_rr[s] <= vw + 1'b1;
          end
          ic_valid[s][vw] <= 1'b0;               // victim: gone until the fill buffer drains
          ic_pfb[s][vw]   <= 1'b0;
          fb_v    <= 1'b1;
          fb_line <= im_line[fid];
          fb_way  <= vw;
          fb_data <= mem_rsp.rdata;
          fb_pf   <= im_pf[fid] && !ic_fill_hit;
        end
        im_st[fid] <= I_FREE;
      end
      if (d_alloc || pq_alloc) begin
        im_st[im_free_i]   <= I_REQ;
        im_line[im_free_i] <= d_alloc ? pa[55:6] : pq_l;
        im_pf[im_free_i]   <= !d_alloc;
        im_drop[im_free_i] <= 1'b0;
      end
      if (d_late) im_pf[d_mi] <= 1'b0;
      // prefetch queue (new candidates are dropped when it is full)
      begin
        logic [3:0] cnt;
        logic [2:0] hd, tl;
        cnt = ipq_cnt; hd = ipq_head; tl = ipq_tail;
        if (pq_pop) begin hd = hd + 1'b1; cnt = cnt - 1'b1; end
        for (int k = 0; k < IC_PF_DEG; k++)
          if (pc_v[k] && cnt != 4'(IPQ)) begin ipq_line[tl] <= pc_l[k]; tl = tl + 1'b1; cnt = cnt + 1'b1; end
        ipq_head <= hd; ipq_tail <= tl; ipq_cnt <= cnt;
      end
      if (ic_flush) begin
        for (int s = 0; s < IC_SETS; s++) for (int w = 0; w < IC_WAYS; w++) ic_valid[s][w] <= 1'b0;
        for (int i = 0; i < IC_MSHR; i++) if (im_st[i] != I_FREE) im_drop[i] <= 1'b1;
        ipq_head <= '0; ipq_tail <= '0; ipq_cnt <= '0;
        fb_v <= 1'b0;
      end

      // ---------------- BTB update (flop state) ----------------
      if (BTB_ON && btb_upd.valid) begin
        if (btb_upd.taken) begin
          btb_v[ui][uw]    <= 1'b1;
          btb_cond[ui][uw] <= btb_upd.cond;
          btb_ctr[ui][uw]  <= (btb_upd.hit && btb_v[ui][uw] && btb_cond[ui][uw]) ?
                              ((btb_ctr[ui][uw] == 2'd3) ? 2'd3 : btb_ctr[ui][uw] + 2'd1) : 2'd2;
          btb_lru[ui]      <= (uw == '0);
        end else if (btb_upd.hit && btb_v[ui][uw]) begin
          if (btb_ctr[ui][uw] == 2'd0) btb_v[ui][uw] <= 1'b0;
          else btb_ctr[ui][uw] <= btb_ctr[ui][uw] - 2'd1;
        end
      end
    end
  end
`ifdef KZ_TRACE
  import "DPI-C" function void kz_stat(input int id, input int n);
  always_ff @(posedge clk) if (rst_n) begin
    if (do_fetch) kz_stat(ST_IC_ACC, 1);
    if (d_alloc) kz_stat(ST_IC_MISS, 1);
    if (f_want && fq_room && !ic_hit && ic_known) kz_stat(ST_IC_STALL, 1);
    if (f_want && fq_room && !ic_known) kz_stat(ST_IC_RDLOST, 1);
    if (pq_alloc) kz_stat(ST_IPF_ISSUE, 1);
    if (tag_hit_pf) kz_stat(ST_IPF_USEFUL, 1);
    if (d_late) kz_stat(ST_IPF_LATE, 1);
  end
`endif
endmodule
